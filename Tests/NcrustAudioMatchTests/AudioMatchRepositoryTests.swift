import XCTest
import Foundation
import NcrustCore
import NcrustNetwork
@testable import NcrustAudioMatch

private final class AudioMatchMockURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var _handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var _requests: [URLRequest] = []

    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _handler
        }
        set {
            lock.lock()
            _handler = newValue
            lock.unlock()
        }
    }

    static var recordedRequests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return _requests
    }

    static func reset() {
        lock.lock()
        _handler = nil
        _requests = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self._requests.append(request)
        Self.lock.unlock()

        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class AudioMatchRepositoryTests: XCTestCase {
    private var tempDir: URL!
    private var mockSession: URLSession!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ncrust-am-repo-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AudioMatchMockURLProtocol.self]
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        mockSession = URLSession(configuration: config)
        AudioMatchMockURLProtocol.reset()
    }

    override func tearDown() {
        AudioMatchMockURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func httpResponse(_ request: URLRequest, status: Int = 200) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    }

    private func bodyString(from request: URLRequest) -> String {
        var data: Data?
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var out = Data()
            let bufSize = 4096
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
            defer { buf.deallocate() }
            while true {
                let n = stream.read(buf, maxLength: bufSize)
                if n <= 0 { break }
                out.append(buf, count: n)
            }
            data = out
        }
        guard let d = data else { return "" }
        return String(data: d, encoding: .utf8) ?? ""
    }

    private func makeRepo() -> (AudioMatchRepository, NcmAPIClient) {
        let client = NcmAPIClient(
            session: mockSession,
            storageDirectory: tempDir,
            initialDeviceId: "0123456789abcdef0123456789abcdef"
        )
        return (AudioMatchRepository(client: client, session: mockSession), client)
    }

    func testMatchFingerprintRequestParamsAndParsedResponse() async throws {
        let (repo, _) = makeRepo()
        let fingerprint = "abc+def/ghi+jkl==/+/+"

        AudioMatchMockURLProtocol.handler = { [self] request in
            let url = request.url!
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(url.host, "interface.music.163.com")
            XCTAssertEqual(url.path, "/api/music/audio/match")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), "识曲接口默认不带登录 Cookie header")

            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(items["algorithmCode"], "shazam_v2")
            XCTAssertEqual(items["duration"], "3")
            XCTAssertEqual(items["sessionId"], "0123456789abcdef")
            XCTAssertEqual(items["times"], "1")
            XCTAssertEqual(items["decrypt"], "1")
            XCTAssertEqual(items["rawdata"], fingerprint, "rawdata 解码后必须等于原指纹")

            let abs = url.absoluteString
            let rawRange = abs.range(of: "rawdata=")!
            let afterRaw = abs[rawRange.upperBound...]
            let rawValue = String(afterRaw.prefix(while: { $0 != "&" }))
            XCTAssertFalse(rawValue.contains("+"))

            let json = """
            {"code":200,"data":{"result":[
              {"startTime":40000,"song":{"id":108914,"name":"江南","ar":[{"name":"林俊杰"}],"al":{"name":"第二天堂"}}},
              {"startTime":1200,"song":{"id":108779,"name":"江南 (Live)","artists":[{"name":"林俊杰"}],"album":{"name":"Live"}}}
            ]}}
            """
            return (httpResponse(request, status: 200), Data(json.utf8))
        }

        let raw = try await repo.matchFingerprint(fingerprint: fingerprint, durationSeconds: 3)
        XCTAssertEqual(raw.count, 2)
        XCTAssertEqual(raw[0], RawAudioMatch(songId: 108914, title: "江南", artistText: "林俊杰", albumText: "第二天堂", startTimeMs: 40000))
        XCTAssertEqual(raw[1].songId, 108779)
        XCTAssertEqual(AudioMatchMockURLProtocol.recordedRequests.count, 1)

        // durationSeconds = 6 传参
        AudioMatchMockURLProtocol.handler = { request in
            let comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            let duration = comps.queryItems?.first(where: { $0.name == "duration" })?.value
            XCTAssertEqual(duration, "6")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{\"code\":200,\"data\":{\"result\":null}}".utf8))
        }
        let empty = try await repo.matchFingerprint(fingerprint: "AAAA==", durationSeconds: 6)
        XCTAssertTrue(empty.isEmpty)
    }

    func testMatchFingerprintErrorPaths() async throws {
        let (repo, _) = makeRepo()

        // HTTP 非 2xx
        AudioMatchMockURLProtocol.handler = { [self] request in
            (httpResponse(request, status: 502), Data("bad gateway".utf8))
        }
        do {
            _ = try await repo.matchFingerprint(fingerprint: "AAAA", durationSeconds: 3)
            XCTFail("HTTP 502 应抛错")
        } catch let error as AudioMatchHTTPError {
            XCTAssertEqual(error, .httpStatus(502))
        }

        // 空白 body
        AudioMatchMockURLProtocol.handler = { [self] request in
            (httpResponse(request, status: 200), Data("   \n  ".utf8))
        }
        do {
            _ = try await repo.matchFingerprint(fingerprint: "AAAA", durationSeconds: 3)
            XCTFail("空白 body 应抛错")
        } catch let error as AudioMatchHTTPError {
            XCTAssertEqual(error, .emptyBody)
        }

        // 业务码 301 -> AudioMatchServiceError(serviceCode: 301)
        AudioMatchMockURLProtocol.handler = { [self] request in
            (httpResponse(request, status: 200), Data("{\"code\":301}".utf8))
        }
        do {
            _ = try await repo.matchFingerprint(fingerprint: "AAAA", durationSeconds: 3)
            XCTFail("code=301 应抛 AudioMatchServiceError")
        } catch let error as AudioMatchServiceError {
            XCTAssertEqual(error.serviceCode, 301)
        }

        // 网络错误原样抛出
        AudioMatchMockURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await repo.matchFingerprint(fingerprint: "AAAA", durationSeconds: 3)
            XCTFail("断网应抛出 URLError")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .notConnectedToInternet)
        }

        // 非法时长不发请求
        AudioMatchMockURLProtocol.reset()
        do {
            _ = try await repo.matchFingerprint(fingerprint: "AAAA", durationSeconds: 5)
            XCTFail("duration=5 应抛错")
        } catch let error as MatchDurationError {
            XCTAssertEqual(error, .unsupported(5))
        }
        XCTAssertTrue(AudioMatchMockURLProtocol.recordedRequests.isEmpty)
    }

    func testHydrateTracksUsesDetailsAndPreservesOrder() async throws {
        let (repo, _) = makeRepo()
        AudioMatchMockURLProtocol.handler = { [self] request in
            XCTAssertTrue(request.url?.path.contains("v3/song/detail") ?? false, "详情请求路径应含 v3/song/detail，实际：\(String(describing: request.url))")
            let body = bodyString(from: request)
            XCTAssertTrue(body.hasPrefix("params="), "eapi 请求体应为 params=<hex>，实际：\(body.prefix(40))")
            let params = String(body.dropFirst("params=".count))
            XCTAssertFalse(params.isEmpty)
            XCTAssertTrue(params.allSatisfy { $0.isHexDigit }, "params 应为 hex 密文")

            let json = """
            {
              "code": 200,
              "songs": [
                {"id": 111, "name": "详情歌名", "ar": [{"id": 10, "name": "详情歌手"}], "al": {"id": 55, "name": "详情专辑", "picUrl": "https://p1.music.126.net/detail.jpg"}, "dt": 200000}
              ],
              "privileges": [
                {"id": 111, "st": 0, "pl": 320000, "fee": 8}
              ]
            }
            """
            return (httpResponse(request, status: 200), Data(json.utf8))
        }

        let raw = [
            RawAudioMatch(songId: 222, title: "退化歌名", artistText: "歌手甲、歌手乙", albumText: "退化专辑", startTimeMs: 40000),
            RawAudioMatch(songId: 111, title: "原始歌名", artistText: "原始歌手", albumText: "原始专辑", startTimeMs: 1200),
            RawAudioMatch(songId: 333, title: "", artistText: "", albumText: "空名专辑", startTimeMs: 500)
        ]
        let tracks = await repo.hydrateTracks(raw: raw)
        XCTAssertEqual(tracks.count, 3)
        XCTAssertEqual(tracks.map(\.song.id), [222, 111, 333], "必须严格保持 raw 原顺序")
        XCTAssertEqual(tracks.map(\.startTimeMs), [40000, 1200, 500])

        // 222 详情未命中 -> 退化字段
        let t0 = tracks[0].song
        XCTAssertEqual(t0.name, "退化歌名")
        XCTAssertEqual(t0.artists, [ArtistItem(name: "歌手甲"), ArtistItem(name: "歌手乙")])
        XCTAssertEqual(t0.album?.name, "退化专辑")
        XCTAssertNil(t0.album?.picUrl)
        XCTAssertEqual(t0.durationMs, 0)

        // 111 详情命中 -> 补全封面/标题/privilege/duration
        let t1 = tracks[1].song
        XCTAssertEqual(t1.name, "详情歌名")
        XCTAssertEqual(t1.artists, [ArtistItem(id: 10, name: "详情歌手")])
        XCTAssertEqual(t1.album?.name, "详情专辑")
        XCTAssertEqual(t1.album?.picUrl, "https://p1.music.126.net/detail.jpg")
        XCTAssertEqual(t1.durationMs, 200000)
        XCTAssertEqual(t1.privilege?.pl, 320000)
        XCTAssertEqual(t1.privilege?.fee, 8)
        XCTAssertEqual(t1.privilege?.st, 0)

        // 333 空标题与空歌手
        let t2 = tracks[2].song
        XCTAssertEqual(t2.name, "333")
        XCTAssertNil(t2.artists)
        XCTAssertEqual(t2.album?.name, "空名专辑")

        // 空 raw 不发请求
        AudioMatchMockURLProtocol.reset()
        let emptyTracks = await repo.hydrateTracks(raw: [])
        XCTAssertTrue(emptyTracks.isEmpty)
        XCTAssertTrue(AudioMatchMockURLProtocol.recordedRequests.isEmpty)
    }

    func testHydrateTracksFallbackWhenDetailFails() async throws {
        let (repo, _) = makeRepo()
        AudioMatchMockURLProtocol.handler = { [self] request in
            (httpResponse(request, status: 500), Data("server error".utf8))
        }

        let raw = [
            RawAudioMatch(songId: 108914, title: "江南", artistText: "林俊杰、周杰伦", albumText: "第二天堂", startTimeMs: 40000),
            RawAudioMatch(songId: 108779, title: "江南 (Live)", artistText: "", albumText: "Live", startTimeMs: 30000)
        ]
        let tracks = await repo.hydrateTracks(raw: raw)
        XCTAssertEqual(tracks.count, 2)
        XCTAssertEqual(tracks[0].song.id, 108914)
        XCTAssertEqual(tracks[0].song.name, "江南")
        XCTAssertEqual(tracks[0].song.artists, [ArtistItem(name: "林俊杰"), ArtistItem(name: "周杰伦")])
        XCTAssertEqual(tracks[0].song.album?.name, "第二天堂")
        XCTAssertNil(tracks[0].song.album?.picUrl)
        XCTAssertEqual(tracks[0].startTimeMs, 40000)

        XCTAssertEqual(tracks[1].song.id, 108779)
        XCTAssertNil(tracks[1].song.artists, "空 artistText 退化时 artists 应为 nil")
        XCTAssertEqual(tracks[1].song.name, "江南 (Live)")
        XCTAssertEqual(tracks[1].song.album?.name, "Live")
        XCTAssertGreaterThanOrEqual(AudioMatchMockURLProtocol.recordedRequests.count, 1)
    }
}
