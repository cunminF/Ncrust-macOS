import XCTest
import Foundation
import NcrustCore
import NcrustCrypto
import NcrustNetwork
@testable import NcrustPlaylist

private struct GateClock {
    let nowMs: LockedBox<Int64>
    let sleeps: LockedBox<[Int64]>
}

final class PlaylistWriteGateTests: XCTestCase {
    func testGateSerializesAndEnforcesIntervalFromFinishTime() async throws {
        let clock = GateClock(nowMs: LockedBox(10_000), sleeps: LockedBox([]))
        let gate = PlaylistWriteGate(
            minIntervalMs: 200,
            nowMs: { clock.nowMs.get() },
            sleepMs: { ms in
                clock.sleeps.update { $0.append(ms) }
                clock.nowMs.update { $0 += ms }
            }
        )
        let active = LockedBox(0)
        let maxActive = LockedBox(0)

        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<6 {
                group.addTask {
                    try await gate.run {
                        let nowActive = active.get() + 1
                        active.set(nowActive)
                        maxActive.update { $0 = max($0, nowActive) }
                        try? await Task.sleep(nanoseconds: 2_000_000)
                        active.update { $0 -= 1 }
                        return i
                    }
                }
            }
            var out: [Int] = []
            for try await v in group { out.append(v) }
            return out
        }

        XCTAssertEqual(Set(results), Set(0..<6))
        XCTAssertEqual(maxActive.get(), 1, "gate must never run two writes concurrently despite actor reentrancy")
        XCTAssertEqual(clock.sleeps.get(), [200, 200, 200, 200, 200], "5 gaps after first write each sleep 200ms")
    }

    func testGateMeasuresIntervalFromPreviousWriteEnd() async throws {
        let clock = GateClock(nowMs: LockedBox(0), sleeps: LockedBox([]))
        let gate = PlaylistWriteGate(
            minIntervalMs: 200,
            nowMs: { clock.nowMs.get() },
            sleepMs: { ms in
                clock.sleeps.update { $0.append(ms) }
                clock.nowMs.update { $0 += ms }
            }
        )
        _ = try await gate.run { 1 }
        clock.nowMs.update { $0 += 150 } // 上一次写结束到本次写开始之间已过 150ms
        _ = try await gate.run { 2 }
        XCTAssertEqual(clock.sleeps.get(), [50], "interval counted from previous write completion (200 - 150 = 50)")
    }

    func testGateRealClockBlocksParallelOverlap() async throws {
        let gate = PlaylistWriteGate(minIntervalMs: 60)
        let starts = LockedBox<[TimeInterval]>([])
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<2 {
                group.addTask {
                    _ = try await gate.run {
                        starts.update { $0.append(Date().timeIntervalSince1970) }
                        try await Task.sleep(nanoseconds: 10_000_000)
                        return i
                    }
                }
            }
            try await group.waitForAll()
        }
        let list = starts.get()
        XCTAssertEqual(list.count, 2)
        XCTAssertGreaterThanOrEqual(abs(list[1] - list[0]), 0.07, "second block start must be >=60ms after first block start")
    }
}

private final class PlaylistRecordingProtocol: URLProtocol {
    struct Config {
        var handler: ((URLRequest, Data?) -> (Int, Data))?
        var requests: [(url: String, cookie: String, body: Data?)] = []
    }

    static let box = LockedBox<Config>(Config())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let cfg = Self.box.get()
        var bodyData = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            var out = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { buffer.deallocate(); stream.close() }
            while stream.hasBytesAvailable {
                let n = stream.read(buffer, maxLength: 4096)
                if n <= 0 { break }
                out.append(buffer, count: n)
            }
            bodyData = out
        }

        let (status, responseData): (Int, Data)
        if let handler = cfg.handler {
            (status, responseData) = handler(request, bodyData)
        } else {
            (status, responseData) = (200, Data("{\"code\":200}".utf8))
        }

        Self.box.update { cfg in
            cfg.requests.append((request.url?.absoluteString ?? "", request.value(forHTTPHeaderField: "Cookie") ?? "", bodyData))
        }

        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseData)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class NetworkPlaylistGatewayTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pl-gw-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        PlaylistRecordingProtocol.box.set(PlaylistRecordingProtocol.Config())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        PlaylistRecordingProtocol.box.set(PlaylistRecordingProtocol.Config())
        super.tearDown()
    }

    private func hexToData(_ hex: String) -> Data {
        var data = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            if let b = UInt8(hex[idx..<next], radix: 16) { data.append(b) }
            idx = next
        }
        return data
    }

    private func decryptPayload(_ body: Data?) -> (path: String, json: [String: Any])? {
        guard let body else { return nil }
        let form = String(data: body, encoding: .utf8) ?? ""
        guard let paramsPart = form.split(separator: "&").first(where: { $0.hasPrefix("params=") }) else { return nil }
        let hex = String(paramsPart.dropFirst("params=".count)).removingPercentEncoding ?? String(paramsPart.dropFirst(7))
        let decrypted = EapiCrypto.decryptResponse(hexToData(hex).base64EncodedString())
        let parts = decrypted.components(separatedBy: "-36cd479b6b5-")
        guard parts.count == 3, let json = try? JSONSerialization.jsonObject(with: Data(parts[1].utf8)) as? [String: Any] else {
            return nil
        }
        return (parts[0], json)
    }

    private func makeClient(cookie: String = "MUSIC_U=token123; __csrf=csrf-xyz; NMTID=abc") async throws -> NcmAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlaylistRecordingProtocol.self]
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        let client = NcmAPIClient(session: session, storageDirectory: tempDir.appendingPathComponent("store"), initialDeviceId: String(repeating: "a", count: 32))
        await client.updateCookieForExplicitLogin(cookie)
        return client
    }

    private func jsonData(_ obj: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: obj)
    }

    func testWriteEncryptsFormSendsIdentityCookieCSRFAndHitsInterfaceHost() async throws {
        let client = try await makeClient()
        PlaylistRecordingProtocol.box.update { cfg in
            cfg.handler = { req, body in
                if req.url?.path == "/eapi/playlist/update/name" {
                    return (200, self.jsonData(["code": 200]))
                }
                return (200, self.jsonData(["code": 200]))
            }
        }
        let gate = PlaylistWriteGate(minIntervalMs: 10)
        let gw = NetworkPlaylistGateway(client: client, credential: client.cookieSession.cookie ?? "", writeGate: gate)

        let r1 = await gw.write(command: PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "  新名字 ", description: "", privacy: 10)))
        let r2 = await gw.write(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [3, 1, 2]))
        XCTAssertEqual(r1.kind, .success)
        XCTAssertEqual(r2.kind, .success)

        let reqs = PlaylistRecordingProtocol.box.get().requests
        XCTAssertEqual(reqs.count, 2)
        for r in reqs {
            XCTAssertTrue(r.url.hasPrefix("https://interface.music.163.com/eapi/"), "playlist write must hit interface.music.163.com, got \(r.url)")
            let cookie = r.cookie
            for token in ["MUSIC_U=token123", "__csrf=csrf-xyz", "NMTID=abc", "os=pc", "appver=3.0.6", "osver=10.0.19045"] {
                XCTAssertTrue(cookie.contains(token), "cookie missing \(token): \(cookie)")
            }
            XCTAssertTrue(cookie.contains("deviceId="), "cookie should include deviceId")
        }

        guard let firstBody = reqs[0].body, let dec1 = decryptPayload(firstBody) else {
            XCTFail("could not decrypt eapi params of first write")
            return
        }
        XCTAssertEqual(dec1.path, "/api/playlist/update/name")
        XCTAssertEqual(dec1.json["id"] as? String, "42")
        XCTAssertEqual(dec1.json["name"] as? String, "新名字")
        XCTAssertEqual(dec1.json["csrf_token"] as? String, "csrf-xyz")
        XCTAssertNil(dec1.json["MUSIC_U"])

        guard let dec2 = decryptPayload(reqs[1].body) else {
            XCTFail("could not decrypt second write")
            return
        }
        XCTAssertEqual(dec2.json["op"] as? String, "update")
        XCTAssertEqual(dec2.json["trackIds"] as? String, "[3,1,2]")
        XCTAssertEqual(dec2.json["imme"] as? String, "false")
        XCTAssertEqual(dec2.json["ex"] as? String, "false")
    }

    func testQueuedWriteAbortsWhenAccountEpochChangesDuringGateWait() async throws {
        let client = try await makeClient()
        PlaylistRecordingProtocol.box.update { cfg in
            cfg.handler = { _, _ in (200, Data("{\"code\":200}".utf8)) }
        }
        let gate = PlaylistWriteGate(minIntervalMs: 400)
        let gw = NetworkPlaylistGateway(client: client, credential: client.cookieSession.cookie ?? "", writeGate: gate)

        async let first = gw.write(command: PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "一", privacy: 10)))
        try? await Task.sleep(nanoseconds: 30_000_000)
        async let second = gw.write(command: PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "二", privacy: 10)))
        try? await Task.sleep(nanoseconds: 40_000_000)
        // 切账号：loginEpoch 递增
        await client.updateCookieForExplicitLogin("MUSIC_U=anotherUserToken; __csrf=newcsrf")

        let r1 = await first
        let r2 = await second
        XCTAssertEqual(r1.kind, .success)
        XCTAssertEqual(r2.kind, .failure)
        XCTAssertEqual(r2.businessCode, 301)
        XCTAssertEqual(PlaylistRecordingProtocol.box.get().requests.count, 1, "queued write after account switch must NOT hit network")
    }

    func testReadGatewayPagingCompletenessAndIdentityCookie() async throws {
        let client = try await makeClient()
        let capturedPaths = LockedBox<[String]>([])
        PlaylistRecordingProtocol.box.update { cfg in
            cfg.handler = { req, body in
                let path = req.url?.path ?? ""
                if let dec = self.decryptPayload(body) {
                    capturedPaths.update { $0.append(path + " offset=" + (dec.json["offset"] as? String ?? "-")) }
                    switch path {
                    case "/eapi/w/nuser/account/get":
                        return (200, self.jsonData(["code": 200, "account": ["id": 555], "profile": ["userId": 555]]))
                    case "/eapi/v6/playlist/detail":
                        XCTAssertEqual(dec.json["n"] as? String, "1")
                        return (200, self.jsonData([
                            "code": 200,
                            "playlist": [
                                "id": 42, "name": "测试", "trackCount": 2, "privacy": 10, "specialType": 0,
                                "creator": ["userId": 555, "nickname": "我"],
                                "trackIds": [["id": 7], ["id": 8]]
                            ]
                        ]))
                    case "/eapi/user/playlist":
                        let offset = dec.json["offset"] as? String ?? ""
                        if offset == "0" {
                            var items: [[String: Any]] = []
                            for i in 1...99 {
                                items.append(["id": 1000 + i, "name": "p\(i)", "trackCount": 1, "specialType": 0, "privacy": 0, "creator": ["userId": 555]])
                            }
                            // 第一页含 1 个特殊歌单 + 1 个重复项
                            items.append(["id": 2000, "name": "我喜欢的音乐", "trackCount": 50, "specialType": 5, "privacy": 0, "creator": ["userId": 555]])
                            items.append(["id": 1001, "name": "dup", "trackCount": 1, "specialType": 0, "privacy": 0, "creator": ["userId": 555]])
                            return (200, self.jsonData(["code": 200, "playlist": items, "more": true]))
                        } else if offset == "100" {
                            return (200, self.jsonData([
                                "code": 200,
                                "playlist": [["id": 3000, "name": "p100", "trackCount": 3, "specialType": 0, "privacy": 0, "creator": ["userId": 555]]],
                                "more": false
                            ]))
                        }
                    default: break
                    }
                }
                return (500, self.jsonData(["code": 200]))
            }
        }

        let gw = NetworkPlaylistGateway(client: client, credential: client.cookieSession.cookie ?? "", writeGate: PlaylistWriteGate(minIntervalMs: 0))
        let uid = try await gw.userId()
        XCTAssertEqual(uid, 555)
        let snap = try await gw.snapshot(id: 42)
        XCTAssertTrue(snap.idsComplete)
        XCTAssertEqual(snap.trackIds, [7, 8])
        XCTAssertTrue(snap.info.isOwnedBy(userId: 555))

        let col = try await gw.collection(userId: uid)
        XCTAssertTrue(col.complete)
        XCTAssertEqual(col.items.count, 100, "99 normal from page 1 (special & dup excluded) + 1 from page 2")
        XCTAssertFalse(col.items.contains { $0.specialType != 0 })
        XCTAssertEqual(Set(col.items.map(\.id)).count, col.items.count)

        let userPlaylistOffsets = capturedPaths.get().filter { $0.contains("/eapi/user/playlist") }
        XCTAssertEqual(userPlaylistOffsets, ["/eapi/user/playlist offset=0", "/eapi/user/playlist offset=100"], "offset advances by requested limit=100 even when special items filtered")
    }

    func testReadGatewayErrorCodeMappingAndHTTPCheck() async throws {
        let client = try await makeClient()
        let mode = LockedBox("301")
        PlaylistRecordingProtocol.box.update { cfg in
            cfg.handler = { _, _ in
                switch mode.get() {
                case "301": return (200, self.jsonData(["code": 301, "msg": "需要登录"]))
                case "403": return (200, self.jsonData(["code": 403]))
                case "405": return (200, self.jsonData(["code": 405]))
                case "http500": return (500, self.jsonData(["code": 200]))
                default: return (200, self.jsonData(["code": 50001]))
                }
            }
        }
        let gw = NetworkPlaylistGateway(client: client, credential: client.cookieSession.cookie ?? "", writeGate: PlaylistWriteGate(minIntervalMs: 0))
        for (m, expected) in [("301", PlaylistProblem.login), ("403", .permission), ("405", .rateLimit), ("http500", .network), ("other", .rejected)] {
            mode.set(m)
            do {
                _ = try await gw.userId()
                XCTFail("expected throw for \(m)")
            } catch let e as PlaylistRequestError {
                XCTAssertEqual(e.problem, expected, "mode \(m)")
            }
        }
    }
}
