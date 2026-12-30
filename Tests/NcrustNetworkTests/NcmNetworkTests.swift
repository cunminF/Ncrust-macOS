import XCTest
import CommonCrypto
import Foundation
@testable import NcrustNetwork
@testable import NcrustCore

final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var recordedRequests: [URLRequest] = []
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        recordedRequests = []
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(request)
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

final class NcmNetworkTests: XCTestCase {
    private var tempDir: URL!
    private var mockSession: URLSession!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ncrust-net-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        mockSession = URLSession(configuration: config)
        MockURLProtocol.reset()
    }

    override func tearDown() {
        MockURLProtocol.reset()
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeResponse(_ request: URLRequest, status: Int = 200, headers: [String: String] = ["Content-Type": "application/json"]) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    /// 测试侧独立 AES-ECB 解密 eapi `params`（不依赖被测模块内部函数，验证密文真实性）。
    private func decryptEAPIHex(_ hex: String) -> String? {
        var bytes = Data()
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 2)
            guard next <= hex.endIndex, let b = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        guard !bytes.isEmpty, bytes.count % 16 == 0 else { return nil }
        let key = [UInt8]("e82ckenh8dichen8".utf8)
        let outCapacity = bytes.count + kCCBlockSizeAES128
        var out = [UInt8](repeating: 0, count: outCapacity)
        var outLen = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outPtr in
            bytes.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                        keyPtr.baseAddress, key.count,
                        nil,
                        dataPtr.baseAddress, bytes.count,
                        outPtr.baseAddress, outCapacity, &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return String(data: Data(out[0..<outLen]), encoding: .utf8)
    }

    private func paramsFromBody(_ request: URLRequest) -> String? {
        var bodyData: Data? = request.httpBody
        if bodyData == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufSize = 4096
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
            defer { buf.deallocate() }
            while true {
                let n = stream.read(buf, maxLength: bufSize)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
            bodyData = data
        }
        guard let data = bodyData else { return nil }
        return parseParamsFromString(String(data: data, encoding: .utf8))
    }

    private func parseParamsFromString(_ bodyStr: String?) -> String? {
        guard let bodyStr else { return nil }
        for part in bodyStr.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.first == "params", kv.count == 2 {
                return String(kv[1])
            }
        }
        return nil
    }

    func testSetCookieSplittingWithExpiresComma() {
        let joined = "MUSIC_U=abc; Expires=Wed, 21 Oct 2027 07:28:00 GMT; Domain=.music.163.com; Path=/; HttpOnly, NMTID=xyz; Expires=Thu, 01 Jan 2027 00:00:00 GMT; Path=/, __csrf=token; Path=/"
        let parts = NcmTransport.splitSetCookieHeader(joined)
        XCTAssertEqual(parts.count, 3)
        XCTAssertTrue(parts[0].contains("MUSIC_U=abc"))
        XCTAssertTrue(parts[0].contains("Wed, 21 Oct"))
        XCTAssertTrue(parts[1].hasPrefix("NMTID=xyz"))
        XCTAssertTrue(parts[2].hasPrefix("__csrf=token"))
    }

    func testPlayReportLogsExactShape() {
        let start = PlayReportEncoder.startplayLogs(songId: 12345, sourceId: "")
        XCTAssertEqual(start, #"[{"action":"startplay","json":{"id":12345,"type":"song","mainsite":"1","mainsiteWeb":"1","content":"id="}}]"#)

        let play = PlayReportEncoder.playLogs(songId: 12345, playedMs: 125600, sourceId: "777", isWifi: true)
        XCTAssertEqual(play, #"[{"action":"play","json":{"download":0,"end":"playend","id":12345,"sourceId":"777","time":125,"type":"song","wifi":0,"source":"list","mainsite":"1","mainsiteWeb":"1","content":"id=777"}}]"#)
        XCTAssertTrue(PlayReportEncoder.reachedCompletion(positionMs: 80000, durationMs: 100000))
        XCTAssertFalse(PlayReportEncoder.reachedCompletion(positionMs: 79999, durationMs: 100000))
    }

    func testEAPIPostEncryptionAndCookieRotationRules() async throws {
        let client = NcmAPIClient(session: mockSession, storageDirectory: tempDir)
        await client.updateCookieForExplicitLogin("MUSIC_U=initialToken; __csrf=csrf123")
        let initialEpoch = client.sessionEpoch()

        var seenRequestCookie: String?
        MockURLProtocol.handler = { req in
            seenRequestCookie = req.value(forHTTPHeaderField: "Cookie")
            let body = """
            {"code":200,"data":[{"id":1001,"url":"https://example.com/a.flac","level":"lossless","code":200,"br":900000,"size":123456}]}
            """
            return (
                self.makeResponse(req, headers: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "MUSIC_U=rotatedToken; Domain=.music.163.com; Path=/; HttpOnly"
                ]),
                Data(body.utf8)
            )
        }

        let result = await client.fetchSongURL(songId: 1001, level: "lossless", privilege: nil)
        XCTAssertEqual(seenRequestCookie, "MUSIC_U=initialToken; __csrf=csrf123")
        XCTAssertEqual(result.url, "https://example.com/a.flac")
        XCTAssertEqual(result.actualLevel, "lossless")
        XCTAssertFalse(result.isLocal)
        // Set-Cookie 轮换：更新当前 Cookie，但不自增 loginEpoch
        XCTAssertTrue(client.cookieSession.cookie?.contains("MUSIC_U=rotatedToken") ?? false)
        XCTAssertEqual(client.sessionEpoch(), initialEpoch, "Set-Cookie 轮换不能自增 loginEpoch")

        // 跨会话/身份请求（如 QR 登录 cookieOverride）带回的 MUSIC_U 不得覆盖当前登录 Cookie
        MockURLProtocol.handler = { req in
            let body = #"{"code":200,"unikey":"abc"}"#
            return (self.makeResponse(req), Data(body.utf8))
        }
        _ = try await client.getLoginQRKey()
        // QR PC cookie 无 MUSIC_U，不应覆盖已登录会话
        XCTAssertTrue(client.cookieSession.cookie?.contains("MUSIC_U=rotatedToken") ?? false)
    }

    func testSongURLFetchLadderOrderAndNoOuterURLFallback() async throws {
        let client = NcmAPIClient(session: mockSession, storageDirectory: tempDir)
        var triedLevels: [String] = []
        MockURLProtocol.handler = { req in
            if let params = self.paramsFromBody(req),
               let decrypted = self.decryptEAPIHex(params) {
                // 格式: /api/...-36cd479b6b5-{json}-36cd479b6b5-md5
                let parts = decrypted.components(separatedBy: "-36cd479b6b5-")
                if parts.count >= 3,
                   let data = parts[1].data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let lv = obj["level"] as? String {
                    triedLevels.append(lv)
                    XCTAssertEqual(obj["encodeType"] as? String, lv == "dolby" ? "mp4" : "flac")
                }
            }
            XCTAssertEqual(req.url?.host, "interface3.music.163.com")
            XCTAssertFalse(req.url?.absoluteString.contains("outer/url") ?? true)
            let body = #"{"code":200,"data":[{"id":1001,"url":null,"code":404,"level":"standard"}]}"#
            return (self.makeResponse(req), Data(body.utf8))
        }

        let result = await client.fetchSongURL(songId: 1001, level: "lossless", privilege: nil)
        XCTAssertNil(result.url, "所有档位失败时绝不能用 outer/url 兜底")
        XCTAssertEqual(triedLevels, ["lossless", "exhigh", "higher", "standard"])
    }

    func testLocalPlaybackProviderShortCircuitsNetwork() async throws {
        let client = NcmAPIClient(session: mockSession, storageDirectory: tempDir)
        let localURL = URL(fileURLWithPath: "/tmp/fake-local-track.flac")
        await client.setLocalPlaybackProvider { id in
            id == 555 ? localURL : nil
        }
        MockURLProtocol.handler = { req in
            XCTFail("本地命中时不应发出任何网络请求，却请求了 \(req.url?.absoluteString ?? "")")
            return (self.makeResponse(req), Data())
        }
        let result = await client.fetchSongURL(songId: 555, level: "lossless")
        XCTAssertTrue(result.isLocal)
        XCTAssertEqual(result.localFileURL, localURL)
    }

    func testLikeWriteWithoutAntiCheatTokenNeverSubmitsWrite() async throws {
        let client = NcmAPIClient(session: mockSession, storageDirectory: tempDir)
        await client.updateCookieForExplicitLogin("MUSIC_U=token123; __csrf=csrf")
        MockURLProtocol.handler = { req in
            let urlString = req.url?.absoluteString ?? ""
            if urlString.contains("/xeapi/") || urlString.contains("/api/bsr/sk/get") {
                XCTFail("缺少合法易盾 token 时绝不能提交 xeapi 写入或公钥请求")
            }
            return (self.makeResponse(req), Data("{}".utf8))
        }
        // 1) token 为 nil（Watchman 不可用）
        await client.setAntiCheatTokenProviderForTesting { nil }
        let outcome = await client.likeSong(songId: 12345, like: true, userId: nil)
        XCTAssertFalse(outcome.submitted)
        XCTAssertFalse(outcome.isConfirmedSuccess)
        // 2) token 为已知会触发 524 的 32 位初始化串（长度不足 64）也必须拒绝
        let shortToken = String(repeating: "a", count: 32)
        await client.setAntiCheatTokenProviderForTesting { shortToken }
        let outcome2 = await client.likeSong(songId: 12345, like: true, userId: nil)
        XCTAssertFalse(outcome2.submitted)
        XCTAssertFalse(outcome2.writeAccepted)
        let writeHits = MockURLProtocol.recordedRequests.filter { $0.url?.path.contains("/xeapi/") ?? false || $0.url?.path.contains("/api/bsr/") ?? false }
        XCTAssertEqual(writeHits.count, 0)
    }

    func testQRKeyRequestShapeAnd803CookieExtraction() async throws {
        let client = NcmAPIClient(session: mockSession, storageDirectory: tempDir)
        MockURLProtocol.handler = { req in
            if req.url?.path.hasSuffix("/unikey") == true {
                XCTAssertEqual(req.url?.host, "interfacepc.music.163.com")
                let ua = req.value(forHTTPHeaderField: "User-Agent") ?? ""
                XCTAssertTrue(ua.contains("NeteaseMusicDesktop"))
                XCTAssertNil(req.value(forHTTPHeaderField: "Referer"))
                let cookie = req.value(forHTTPHeaderField: "Cookie") ?? ""
                XCTAssertTrue(cookie.contains("os=pc"))
                XCTAssertTrue(cookie.contains("appver=3.1.17.204416"))
                if let params = self.paramsFromBody(req), let plain = self.decryptEAPIHex(params) {
                    XCTAssertTrue(plain.contains(#""type":3"#), "type 必须是数值 3，实际：\(plain)")
                    XCTAssertTrue(plain.contains(#""e_r":false"#), "e_r 必须是布尔 false，实际：\(plain)")
                } else {
                    XCTFail("请求 params 为空或无法解密")
                }
                return (self.makeResponse(req), Data(#"{"code":200,"unikey":"unikey-xyz"}"#.utf8))
            } else {
                // 803 多条 Set-Cookie：空 MUSIC_U 与真 MUSIC_U 混合
                let resp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                // 用 allHeaderFields 一次性多值字典无法直接构造重复 key，走 set-cookie2/多行合并后由 splitter 处理
                _ = resp
                let multiResp = HTTPURLResponse(
                    url: req.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "MUSIC_U=; Max-Age=0; Path=/; Domain=.music.163.com, MUSIC_U=realNewToken; Path=/; Domain=.music.163.com; HttpOnly, __csrf=newcsrf; Path=/"
                    ]
                )!
                return (multiResp, Data(#"{"code":803,"message":"登录成功"}"#.utf8))
            }
        }

        let key = try await client.getLoginQRKey()
        XCTAssertEqual(key.unikey, "unikey-xyz")
        XCTAssertEqual(key.qrContent, "https://music.163.com/login?codekey=unikey-xyz")

        let status = try await client.checkLoginQR(key: key.unikey)
        XCTAssertEqual(status.code, 803)
        XCTAssertNotNil(status.cookie)
        XCTAssertTrue(status.cookie?.contains("MUSIC_U=realNewToken") ?? false)
        // 803 的 Set-Cookie 会像安卓拦截器一样在未登录时自动合并，但不增加 loginEpoch
        let epochBeforeCommit = client.sessionEpoch()
        await client.updateCookieForExplicitLogin(status.cookie)
        XCTAssertEqual(client.sessionEpoch(), epochBeforeCommit + 1)
        XCTAssertEqual(client.currentCookie(), status.cookie)

        // 已登录状态下，PC 扫码通道（无 MUSIC_U 的 mock Cookie）带回的 MUSIC_U 不能覆盖已有会话
        await client.updateCookieForExplicitLogin("MUSIC_U=existingUserToken; __csrf=old")
        let epochExisting = client.sessionEpoch()
        _ = try await client.checkLoginQR(key: "other-key")
        XCTAssertEqual(client.currentCookie(), "MUSIC_U=existingUserToken; __csrf=old")
        XCTAssertEqual(client.sessionEpoch(), epochExisting)
    }

    func testSongJSONParserAliasesAndPrivilege() {
        let dict: [String: Any] = [
            "id": 42,
            "name": "测试歌曲",
            "artists": [["id": 7, "name": "歌手甲"], ["name": "歌手乙"]],
            "album": ["id": 9, "name": "专辑A", "picUrl": "https://p.example/1.jpg"],
            "duration": 215000
        ]
        let song = SongJSONParser.parseTrack(dict, privilege: SongPrivilege(st: -1, pl: 320000, fee: 1))
        XCTAssertEqual(song.id, 42)
        XCTAssertEqual(song.artists?.count, 2)
        XCTAssertEqual(song.artistsText, "歌手甲 / 歌手乙")
        XCTAssertEqual(song.artists?[1].id, nil)
        XCTAssertEqual(song.durationMs, 215000)
        XCTAssertEqual(song.privilege?.st, -1)
        XCTAssertEqual(song.coverUrl, "https://p.example/1.jpg")
    }
}
