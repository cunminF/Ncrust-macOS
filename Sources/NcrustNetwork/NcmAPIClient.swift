import Foundation
import NcrustCrypto
import NcrustCore

public struct UserProfileInfo: Equatable, Codable {
    public var userId: Int64
    public var nickname: String
    public var avatarUrl: String

    public init(userId: Int64, nickname: String, avatarUrl: String) {
        self.userId = userId
        self.nickname = nickname
        self.avatarUrl = avatarUrl
    }
}

public enum SessionCheckResult {
    case valid
    case invalid
    case unknown
}

public struct LikeWriteOutcome: Equatable {
    public var submitted: Bool
    public var writeAccepted: Bool
    public var code: Int?
    public var confirmedByReadBack: Bool?
    public var detail: String

    public init(submitted: Bool, writeAccepted: Bool, code: Int?, confirmedByReadBack: Bool?, detail: String) {
        self.submitted = submitted
        self.writeAccepted = writeAccepted
        self.code = code
        self.confirmedByReadBack = confirmedByReadBack
        self.detail = detail
    }

    /// 只有红心歌单读回确认一致才算已确认；`writeAccepted` 仅代表服务端返回 200/502 受理。
    public var isConfirmedSuccess: Bool { confirmedByReadBack == true }
}

public actor NcmAPIClient {
    public static let baseURL = "https://music.163.com"
    public static let apiURL = "https://interface.music.163.com"
    public static let interfaceURL = "https://interface3.music.163.com"
    public static let interfacePCURL = "https://interfacepc.music.163.com"
    public static let clientLogURL = "https://clientlog.music.163.com"
    public static let xeapiURL = "https://interface3.music.163.com"


    static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    static let pcUA = "Mozilla/5.0 (Windows NT 10.0; WOW64) AppleWebKit/537.36 (KHTML, like Gecko) Safari/537.36 Chrome/91.0.4472.164 NeteaseMusicDesktop/3.1.29.205117"
    static let osxUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    static let formContentType = "application/x-www-form-urlencoded;charset=utf-8"

    public nonisolated let cookieSession: CookieSession
    public nonisolated let urlSession: URLSession
    private let transport: NcmTransport
    private let xeapiState: XeapiStateManager
    var localPlaybackProvider: (@Sendable (Int64) async -> URL?)?
    var antiCheatTokenProviderForTesting: (@Sendable () async -> String?)?

    func setAntiCheatTokenProviderForTesting(_ provider: (@Sendable () async -> String?)?) {
        antiCheatTokenProviderForTesting = provider
    }

    public init(session: URLSession? = nil, storageDirectory: URL? = nil, initialDeviceId: String? = nil) {
        let transport = NcmTransport(session: session)
        let cookieSession = CookieSession(directory: storageDirectory, initialDeviceId: initialDeviceId)
        self.transport = transport
        self.urlSession = session ?? transport.defaultSession
        self.cookieSession = cookieSession
        let dir = storageDirectory ?? AppPaths.supportDirectory
        AppPaths.ensureDirectory(dir, mode: 0o700)
        let cs = cookieSession
        self.xeapiState = XeapiStateManager(
            directory: dir,
            deviceId: cs.deviceId,
            transport: transport,
            onSetCookies: { host, requestCookie, setCookies in
                cs.applySetCookies(host: host, requestCookie: requestCookie, setCookieHeaders: setCookies)
            }
        )
    }

    public func setLocalPlaybackProvider(_ provider: (@Sendable (Int64) async -> URL?)?) {
        self.localPlaybackProvider = provider
    }

    public nonisolated func sessionEpoch() -> Int { cookieSession.loginEpoch }
    public nonisolated func currentCookie() -> String? { cookieSession.cookie }

    public func updateCookieForExplicitLogin(_ cookie: String?) async {
        cookieSession.replaceCookie(cookie)
        await xeapiState.clearSession()
    }

    public func logout() async {
        cookieSession.replaceCookie(nil, explicitLogout: true)
        await xeapiState.clearSession()
    }

    public nonisolated func reportApiCode(_ code: Int) -> Bool {
        code == 301
    }

    // MARK: - 底层传输封装（对齐 RetrofitClient）

    @discardableResult
    public func eapiPost(
        path: String,
        fields: [(String, String)],
        useInterface: Bool = false,
        cookieOverride: String? = nil
    ) async throws -> RawHTTPResponse {
        let host = useInterface ? Self.interfaceURL : Self.apiURL
        let eapiPath = path.hasPrefix("/eapi/") ? path : "/eapi/" + path.replacingOccurrences(of: "^/api/", with: "", options: .regularExpression)
        let fullURLString = host + eapiPath
        let payloadJson = OrderedJSON.object(fields.map { ($0.0, .string($0.1)) }).toJSONString()
        let params = EapiCrypto.encryptParams(url: fullURLString, payloadJson: payloadJson)
        let cookie = cookieOverride ?? cookieSession.cookie ?? ""

        guard let url = URL(string: fullURLString) else {
            throw NcmAPIError.invalidResponse("URL 非法: \(fullURLString)")
        }
        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: [
                ("Content-Type", Self.formContentType),
                ("User-Agent", Self.ua),
                ("Referer", "https://music.163.com/"),
                ("Cookie", cookie)
            ],
            body: NcmTransport.formBodyData([("params", params)])
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookie, setCookieHeaders: response.setCookies)
        return response
    }

    public func eapiPostJson(
        path: String,
        object: OrderedJSON,
        host: String? = nil,
        ua: String? = nil,
        includeReferer: Bool = true,
        cookieOverride: String? = nil
    ) async throws -> RawHTTPResponse {
        let base = host ?? Self.apiURL
        let eapiPath = path.hasPrefix("/eapi/") ? path : "/eapi/" + path.replacingOccurrences(of: "^/api/", with: "", options: .regularExpression)
        let fullURLString = base + eapiPath
        let params = EapiCrypto.encryptParams(url: fullURLString, payloadJson: object.toJSONString())
        let cookie = cookieOverride ?? cookieSession.cookie ?? ""
        var headers: [(String, String)] = [
            ("Content-Type", Self.formContentType),
            ("User-Agent", ua ?? Self.ua)
        ]
        if includeReferer { headers.append(("Referer", "https://music.163.com/")) }
        if !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        guard let url = URL(string: fullURLString) else { throw NcmAPIError.invalidResponse("URL 非法") }
        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: headers,
            body: NcmTransport.formBodyData([("params", params)])
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookie, setCookieHeaders: response.setCookies)
        return response
    }

    private func eapiPostWithIdentity(
        host: String,
        ua: String,
        path: String,
        payloadJson: String,
        cookieHeader: String
    ) async throws -> RawHTTPResponse {
        let eapiPath = path.hasPrefix("/eapi/") ? path : "/eapi/" + path.replacingOccurrences(of: "^/api/", with: "", options: .regularExpression)
        let fullURLString = host + eapiPath
        let params = EapiCrypto.encryptParams(url: fullURLString, payloadJson: payloadJson)
        guard let url = URL(string: fullURLString) else { throw NcmAPIError.invalidResponse("URL 非法") }
        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: [
                ("Content-Type", Self.formContentType),
                ("User-Agent", ua),
                ("Cookie", cookieHeader)
            ],
            body: NcmTransport.formBodyData([("params", params)])
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookieHeader, setCookieHeaders: response.setCookies)
        return response
    }

    public func restGet(pathAndQuery: String, useInterface: Bool = false) async throws -> RawHTTPResponse {
        let base = useInterface ? Self.interfaceURL : Self.baseURL
        guard let url = URL(string: base + pathAndQuery) else { throw NcmAPIError.invalidResponse("URL 非法") }
        let cookie = cookieSession.cookie
        var headers: [(String, String)] = [
            ("User-Agent", Self.ua),
            ("Referer", "https://music.163.com/")
        ]
        if let cookie, !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let response = try await transport.send(method: "GET", url: url, headers: headers)
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookie, setCookieHeaders: response.setCookies)
        return response
    }

    public func restPostForm(path: String, fields: [(String, String)]) async throws -> RawHTTPResponse {
        guard let url = URL(string: Self.baseURL + path) else { throw NcmAPIError.invalidResponse("URL 非法") }
        let cookie = cookieSession.cookie
        var headers: [(String, String)] = [
            ("Content-Type", Self.formContentType),
            ("User-Agent", Self.ua),
            ("Referer", "https://music.163.com/")
        ]
        if let cookie, !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: headers,
            body: NcmTransport.formBodyData(fields)
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookie, setCookieHeaders: response.setCookies)
        return response
    }

    public func weapiPost(path: String, payloadJson: String) async throws -> RawHTTPResponse {
        var payloadObj = (try? JSONSerialization.jsonObject(with: Data(payloadJson.utf8))) as? [String: Any] ?? [:]
        if let csrf = cookieSession.csrfToken(), !csrf.isEmpty, payloadObj["csrf_token"] == nil {
            payloadObj["csrf_token"] = csrf
        }
        let serialized = (try? JSONSerialization.data(withJSONObject: payloadObj, options: [])).flatMap { String(data: $0, encoding: .utf8) } ?? payloadJson
        let (params, encSecKey) = WeapiCrypto.encryptParams(payloadJson: serialized)

        let weapiPath = path.hasPrefix("/api/") ? "/weapi/" + path.dropFirst("/api/".count) : path
        guard let url = URL(string: Self.baseURL + weapiPath) else { throw NcmAPIError.invalidResponse("URL 非法") }
        let cookie = cookieSession.cookie
        var headers: [(String, String)] = [
            ("Content-Type", Self.formContentType),
            ("User-Agent", Self.ua),
            ("Referer", "https://music.163.com/"),
            ("Origin", "https://music.163.com")
        ]
        if let cookie, !cookie.isEmpty { headers.append(("Cookie", cookie)) }
        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: headers,
            body: NcmTransport.formBodyData([("params", params), ("encSecKey", encSecKey)])
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookie, setCookieHeaders: response.setCookies)
        return response
    }

    // MARK: - xeapi（收藏唯一通道，checkToken 来自 WatchmanTokenProvider）

    public func xeapiPost(
        uri: String,
        pairs: [(String, String)],
        antiCheat: Bool,
        cookieOverride: String? = nil
    ) async throws -> String {
        let token: String?
        if antiCheat {
            // 真机实测 ac.dun.163yun.com/v3/b 返回的是 32 位初始化串，用作 checkToken 必回 524；
            // 改用易盾 Watchman SDK（tool.min.js）在本进程 WKWebView 内 getToken(businessId) 取真 token。
            // token 每次现取且必须非空、长度符合易盾密文形态（拒绝 32 位初始化串），取不到绝不提交写请求。
            if let custom = antiCheatTokenProviderForTesting {
                token = await custom()
            } else {
                token = await WatchmanTokenProvider.freshToken()
            }
            guard let token, token.count >= 64 else {
                throw NcmAPIError.antiCheatUnavailable
            }
        } else {
            token = nil
        }

        let bodyPairs: [(String, String)]
        if let token {
            bodyPairs = pairs.filter { $0.0 != "checkToken" } + [("checkToken", token)]
        } else {
            bodyPairs = pairs
        }

        let keyState = try await xeapiState.ensureKeyState()
        let session = await xeapiState.currentSession()
        let rng = XeapiCrypto.randomRng()
        let encrypted = XeapiCrypto.encryptRequest(
            pairs: bodyPairs,
            keyState: keyState,
            os: XeapiIdentity.os,
            session: session,
            rng: rng
        )

        let cleanURI = uri.hasPrefix("/api/") ? String(uri.dropFirst("/api".count)) : uri
        guard let url = URL(string: Self.xeapiURL + "/xeapi" + cleanURI) else {
            throw NcmAPIError.invalidResponse("xeapi URL 非法")
        }

        let credential = cookieOverride ?? cookieSession.cookie ?? ""
        let deviceId = cookieSession.deviceId
        let buildver = String(String(Int64(Date().timeIntervalSince1970 * 1000) / 1000).prefix(10))

        var cookieMap: [(String, String)] = []
        var seenKeys: [String] = []
        for part in credential.split(separator: ";") {
            let seg = part.trimmingCharacters(in: .whitespaces)
            guard let eq = seg.firstIndex(of: "="), eq != seg.startIndex else { continue }
            let key = String(seg[..<eq]).trimmingCharacters(in: .whitespaces)
            let val = String(seg[seg.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let idx = cookieMap.firstIndex(where: { $0.0 == key }) {
                cookieMap[idx].1 = val
            } else {
                cookieMap.append((key, val))
                seenKeys.append(key)
            }
        }
        func setCookieField(_ k: String, _ v: String) {
            if let idx = cookieMap.firstIndex(where: { $0.0 == k }) {
                cookieMap[idx].1 = v
            } else {
                cookieMap.append((k, v))
                seenKeys.append(k)
            }
        }
        setCookieField("os", XeapiIdentity.os)
        setCookieField("osver", XeapiIdentity.osVersion)
        setCookieField("appver", XeapiIdentity.appVersion)
        setCookieField("buildver", buildver)
        setCookieField("deviceId", deviceId)
        setCookieField("sDeviceId", deviceId)
        for (k, v) in XeapiIdentity.deviceCookies() {
            setCookieField(k, v)
        }

        let cookiePairs = cookieMap.map { ($0.0, $0.1) }
        let cookieHeader = cookiePairs.map { "\($0.0)=\($0.1)" }.joined(separator: "; ")
        let musicU = cookiePairs.first(where: { $0.0 == "MUSIC_U" })?.1
        let musicA = cookiePairs.first(where: { $0.0 == "MUSIC_A" })?.1
        let musicTU = cookiePairs.first(where: { $0.0 == "MUSIC_TU" })?.1

        var headers: [(String, String)] = [
            ("Content-Type", Self.formContentType),
            ("User-Agent", XeapiIdentity.userAgent),
            ("X-Client-Enc-State", "ENCRYPTED"),
            ("x-aeapi", "true"),
            ("x-deviceid", deviceId),
            ("x-sdeviceid", deviceId),
            ("x-os", XeapiIdentity.os),
            ("x-osver", XeapiIdentity.osVersion),
            ("x-appver", XeapiIdentity.appVersion),
            ("x-buildver", buildver),
            ("Cookie", cookieHeader)
        ]
        if let musicU, !musicU.isEmpty { headers.append(("x-music-u", musicU)) }
        if let musicA, !musicA.isEmpty { headers.append(("x-music-a", musicA)) }
        if let musicTU, !musicTU.isEmpty { headers.append(("x-music-tu", musicTU)) }
        if let token { headers.append(("X-antiCheatToken", token)) }

        let response = try await transport.send(
            method: "POST",
            url: url,
            headers: headers,
            body: Data(encrypted.body.utf8),
            timeout: 20,
            allowRedirects: false
        )
        await xeapiState.updateSession(
            id: response.headerValue("x-encr-ssid"),
            key: response.headerValue("x-encr-sskey")
        )
        cookieSession.applySetCookies(host: response.url?.host ?? url.host, requestCookie: cookieHeader, setCookieHeaders: response.setCookies)

        guard response.isSuccess else {
            throw NcmAPIError.httpStatus(response.statusCode, "xeapi http")
        }

        if !response.data.isEmpty {
            if let decrypted = try? XeapiCrypto.decryptResponse(response.data), !decrypted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return decrypted
            }
            let plain = response.bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if plain.hasPrefix("{") || plain.hasPrefix("[") {
                return plain
            }
        }
        await xeapiState.invalidateKeyState()
        throw NcmAPIError.xeapiDecryptFailed
    }

    // MARK: - 扫码登录（PC 客户端身份 type=3）

    public func getLoginQRKey() async throws -> (unikey: String, qrContent: String, qrimg: String?) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let envelope = QrLoginProtocol.unikeyEnvelopeJSON(
            deviceId: cookieSession.deviceId,
            nowMs: nowMs,
            requestSuffix: Int.random(in: 0..<1000)
        )
        let response = try await eapiPostWithIdentity(
            host: Self.interfacePCURL,
            ua: Self.pcUA,
            path: QrLoginProtocol.unikeyPath,
            payloadJson: envelope.payloadJson,
            cookieHeader: envelope.cookie
        )
        let root = try NcmTransport.jsonObject(response.data)
        guard jInt(root["code"], default: -1) == 200, let unikey = jString(root["unikey"]), !unikey.isEmpty else {
            throw NcmAPIError.businessCode(jInt(root["code"], default: -1) ?? -1, "申请二维码 key 失败")
        }
        let qrimg = jString(root["qrimg"]).flatMap { $0.isEmpty ? nil : $0 }
        return (unikey, QrLoginProtocol.qrContent(unikey: unikey), qrimg)
    }

    public func checkLoginQR(key: String) async throws -> (code: Int, cookie: String?) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let envelope = QrLoginProtocol.clientLoginEnvelopeJSON(
            unikey: key,
            deviceId: cookieSession.deviceId,
            nowMs: nowMs,
            requestSuffix: Int.random(in: 0..<1000)
        )
        let response = try await eapiPostWithIdentity(
            host: Self.interfacePCURL,
            ua: Self.pcUA,
            path: QrLoginProtocol.clientLoginPath,
            payloadJson: envelope.payloadJson,
            cookieHeader: envelope.cookie
        )
        let root = try? NcmTransport.jsonObject(response.data)
        let code = jInt(root?["code"], default: -1) ?? -1
        if code == 803 {
            let cookie = QrLoginProtocol.sessionCookie(fromSetCookies: response.setCookies)
            return (code, cookie)
        }
        return (code, nil)
    }

    public func validateSession(cookie: String) async -> SessionCheckResult {
        do {
            let response = try await eapiPost(
                path: "/eapi/w/nuser/account/get",
                fields: [],
                cookieOverride: cookie
            )
            guard let root = try? NcmTransport.jsonObject(response.data) else { return .unknown }
            return root["account"] is [String: Any] ? .valid : .invalid
        } catch {
            return .unknown
        }
    }

    // MARK: - 播放上报（os=osx）

    public func reportStartPlay(songId: Int64, sourceId: String = "", isTrial: Bool = false) {
        guard !isTrial, cookieSession.hasLoginCredential else { return }
        let logs = PlayReportEncoder.startplayLogs(songId: songId, sourceId: sourceId)
        Task { [weak self] in
            try? await self?.sendOsxWeblog(logs: logs)
        }
    }

    public func reportPlayComplete(songId: Int64, playedMs: Int64, sourceId: String = "", isTrial: Bool = false, isWifi: Bool = true) {
        guard !isTrial, cookieSession.hasLoginCredential else { return }
        let logs = PlayReportEncoder.playLogs(songId: songId, playedMs: playedMs, sourceId: sourceId, isWifi: isWifi)
        Task { [weak self] in
            try? await self?.sendOsxWeblog(logs: logs)
        }
    }

    private func sendOsxWeblog(logs: String) async throws {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        var cookieMap: [String: String] = [:]
        for part in (cookieSession.cookie ?? "").split(separator: ";") {
            let seg = part.trimmingCharacters(in: .whitespaces)
            if let eq = seg.firstIndex(of: "=") {
                cookieMap[String(seg[..<eq])] = String(seg[seg.index(after: eq)...])
            }
        }
        let envelope = QrLoginProtocol.osxEnvelopeJSON(
            logsJsonString: logs,
            deviceId: cookieSession.deviceId,
            csrf: cookieSession.csrfToken() ?? "",
            musicU: cookieMap["MUSIC_U"],
            musicA: cookieMap["MUSIC_A"],
            nowMs: nowMs,
            requestSuffix: Int.random(in: 0..<1000)
        )
        _ = try await eapiPostWithIdentity(
            host: Self.clientLogURL,
            ua: Self.osxUA,
            path: "/api/feedback/weblog",
            payloadJson: envelope.payloadJson,
            cookieHeader: envelope.cookie
        )
    }

    // MARK: - 收藏单曲（xeapi 唯一通道，严禁老通道回退与自动重放）

    public func writeLikeOnce(songId: Int64, like: Bool) async throws -> Int {
        let text = try await xeapiPost(
            uri: "/api/v1/radio/like",
            pairs: [
                ("trackId", String(songId)),
                ("time", "3"),
                ("alg", "itembased"),
                ("like", like ? "true" : "false"),
                ("rqRefer", ""),
                ("songRqRefer", ""),
                ("mode", ""),
                ("subMode", ""),
                ("source", "userfm")
            ],
            antiCheat: true
        )
        guard let data = text.data(using: .utf8), let root = try? NcmTransport.jsonObject(data) else { return -1 }
        let code = jInt(root["code"], default: -1) ?? -1
        if code == 301 { _ = reportApiCode(301) }
        return code
    }

    /// 200 正常成功；502 表示曲目已在期望状态（xeapi 通道专属语义，见 spec/api/xeapi.md §6）。
    public static func isLikeWriteAcceptedCode(_ code: Int) -> Bool {
        code == 200 || code == 502
    }

    public func likeSong(songId: Int64, like: Bool, userId: Int64?) async -> LikeWriteOutcome {
        let epochBefore = cookieSession.loginEpoch
        do {
            let code = try await writeLikeOnce(songId: songId, like: like)
            let accepted = Self.isLikeWriteAcceptedCode(code)
            var readBackOK: Bool? = nil
            var readBackFailed = false
            if let userId, userId > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                do {
                    let ids = try await fetchLikedTrackIdsOrThrow(uid: userId)
                    readBackOK = ids.contains(songId) == like
                } catch {
                    readBackFailed = true
                }
            }
            guard cookieSession.loginEpoch == epochBefore else {
                return LikeWriteOutcome(submitted: true, writeAccepted: false, code: code, confirmedByReadBack: nil, detail: "账号已变更，忽略旧账号写入结果")
            }
            let detail: String
            if readBackOK == true {
                detail = "读回已确认"
            } else if code == 524 {
                detail = "服务端返回 524「当前环境异常，已取消喜欢」（风控码），未走老通道"
            } else if accepted {
                detail = readBackFailed || readBackOK == nil ? "写入已受理（200/502），红心歌单读回失败" : "写入已受理（200/502），读回暂未看到目标状态"
            } else {
                detail = "服务端未接受 code=\(code)"
            }
            return LikeWriteOutcome(
                submitted: true,
                writeAccepted: accepted,
                code: code,
                confirmedByReadBack: readBackOK,
                detail: detail
            )
        } catch let error as NcmAPIError {
            if case .antiCheatUnavailable = error {
                return LikeWriteOutcome(submitted: false, writeAccepted: false, code: nil, confirmedByReadBack: nil, detail: "未能获取易盾反作弊 token，本次未提交（不携带空 token 写入）")
            }
            return LikeWriteOutcome(submitted: true, writeAccepted: false, code: nil, confirmedByReadBack: nil, detail: error.localizedDescription)
        } catch {
            return LikeWriteOutcome(submitted: true, writeAccepted: false, code: nil, confirmedByReadBack: nil, detail: "写入结果未知：\(error.localizedDescription)（不会自动重放）")
        }
    }

    public static func subAlbumResultCode(_ body: String) -> Int {
        guard let data = body.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return -1 }
        return jInt(obj["code"], default: -1) ?? -1
    }
}
