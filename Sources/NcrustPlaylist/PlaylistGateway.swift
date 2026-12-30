import Foundation
import NcrustCore
import NcrustNetwork

public protocol PlaylistGateway: Sendable {
    func userId() async throws -> Int64
    func snapshot(id: Int64) async throws -> PlaylistSnapshot
    func collection(userId: Int64) async throws -> PlaylistCollection
    func write(command: PlaylistCommand) async -> PlaylistWriteResult
}

/// 绑定发起时刻凭据与登录代数的网络歌单网关。
/// 所有请求打 `interface.music.163.com` 的 eapi，带客户端身份 Cookie（os/appver/osver/deviceId），写请求附 csrf_token。
public final class NetworkPlaylistGateway: PlaylistGateway, @unchecked Sendable {
    private let client: NcmAPIClient
    private let credential: String
    private let epoch: Int
    private let deviceId: String
    private let writeGate: PlaylistWriteGate
    private let onBusinessCode: (@Sendable (Int) -> Void)?

    public init(
        client: NcmAPIClient,
        credential: String,
        deviceId: String? = nil,
        epoch: Int? = nil,
        writeGate: PlaylistWriteGate = .shared,
        onBusinessCode: (@Sendable (Int) -> Void)? = nil
    ) {
        self.client = client
        self.credential = credential
        self.epoch = epoch ?? client.sessionEpoch()
        self.deviceId = deviceId ?? client.cookieSession.deviceId
        self.writeGate = writeGate
        self.onBusinessCode = onBusinessCode
    }

    private var identityCookie: String {
        ClientIdentity.withIdentity(userCookie: credential, deviceId: deviceId)
    }

    private func read(path: String, fields: [(String, String)]) async throws -> [String: Any] {
        let response: RawHTTPResponse
        do {
            response = try await client.eapiPost(
                path: path,
                fields: fields,
                useInterface: false,
                cookieOverride: identityCookie
            )
        } catch {
            if error is CancellationError { throw error }
            throw PlaylistRequestError(problem: .network)
        }
        guard response.isSuccess else {
            throw PlaylistRequestError(problem: response.statusCode == 405 ? .rateLimit : .network)
        }
        guard let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] else {
            throw PlaylistRequestError(problem: .network)
        }
        let code = plInt(root["code"], fallback: -1)
        reportIfCurrent(code)
        guard code == 200 else {
            throw PlaylistRequestError(problem: Self.problemForReadCode(code))
        }
        return root
    }

    private func reportIfCurrent(_ code: Int) {
        guard client.sessionEpoch() == epoch else { return }
        _ = client.reportApiCode(code)
        onBusinessCode?(code)
    }

    private static func problemForReadCode(_ code: Int) -> PlaylistProblem {
        switch code {
        case 301: return .login
        case 401, 403: return .permission
        case 405: return .rateLimit
        default: return .rejected
        }
    }

    public func userId() async throws -> Int64 {
        let root = try await read(path: "/eapi/w/nuser/account/get", fields: [])
        if let account = root["account"] as? [String: Any] {
            let id = plInt64(account["id"], fallback: 0)
            if id > 0 { return id }
        }
        if let profile = root["profile"] as? [String: Any] {
            let id = plInt64(profile["userId"], fallback: 0)
            if id > 0 { return id }
        }
        throw PlaylistRequestError(problem: .login)
    }

    /// 写前快照只取 `n=1` 的元数据与完整 `trackIds` 数组，不为写确认拉全量曲目详情。
    public func snapshot(id: Int64) async throws -> PlaylistSnapshot {
        let root = try await read(
            path: "/eapi/v6/playlist/detail",
            fields: [("id", String(id)), ("n", "1"), ("s", "0")]
        )
        guard let playlist = root["playlist"] as? [String: Any] else {
            throw PlaylistRequestError(problem: .incomplete)
        }
        let snapshot = PlaylistProtocol.parseSnapshot(playlist)
        guard snapshot.info.id == id else {
            throw PlaylistRequestError(problem: .incomplete)
        }
        return snapshot
    }

    /// 分页步长按请求的 limit=100 推进（offset=page*100），不按过滤后可见条数推进；最多 50 页有界结束。
    public func collection(userId: Int64) async throws -> PlaylistCollection {
        var map: [Int64: PlaylistSummary] = [:]
        var order: [Int64] = []
        var seen = Set<Int64>()
        let pageLimit = 100

        for page in 0..<50 {
            let root = try await read(
                path: "/eapi/user/playlist",
                fields: [
                    ("uid", String(userId)),
                    ("limit", String(pageLimit)),
                    ("offset", String(page * pageLimit)),
                    ("includeVideo", "false")
                ]
            )
            guard let array = root["playlist"] as? [[String: Any]] else {
                return PlaylistCollection(items: orderedItems(order: order, map: map), complete: false)
            }
            var added = 0
            for raw in array {
                let info = PlaylistProtocol.parseInfo(raw)
                if info.id > 0, seen.insert(info.id).inserted { added += 1 }
                if info.id > 0, info.specialType == 0 {
                    if map[info.id] == nil { order.append(info.id) }
                    map[info.id] = info
                }
            }
            if root["more"] != nil && !plBool(root["more"], fallback: false) {
                return PlaylistCollection(items: orderedItems(order: order, map: map), complete: true)
            }
            if added == 0 || array.isEmpty || root["more"] == nil {
                break
            }
        }
        return PlaylistCollection(items: orderedItems(order: order, map: map), complete: false)
    }

    private func orderedItems(order: [Int64], map: [Int64: PlaylistSummary]) -> [PlaylistSummary] {
        order.compactMap { map[$0] }
    }

    public func write(command: PlaylistCommand) async -> PlaylistWriteResult {
        guard let request = PlaylistProtocol.requestFor(command: command) else {
            return .failure(code: -1, message: "invalid command")
        }
        let requestStartEpoch = client.sessionEpoch()
        do {
            return try await writeGate.run { [client, credential, identityCookie, onBusinessCode] in
                // 排队限速期间可能退出登录或切账号：等待结束后再次核对，未发出请求直接中止。
                guard client.sessionEpoch() == requestStartEpoch, client.sessionEpoch() == self.epoch else {
                    return PlaylistWriteResult.failure(code: 301, message: "account changed", httpCode: 200)
                }
                var body = request.payload
                if let csrf = Self.csrfFromCookie(credential), !csrf.isEmpty {
                    body["csrf_token"] = csrf
                }
                let fields = body.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
                do {
                    let response = try await client.eapiPost(
                        path: request.path,
                        fields: fields,
                        useInterface: false,
                        cookieOverride: identityCookie
                    )
                    let result = PlaylistProtocol.parseWriteResponse(httpCode: response.statusCode, data: response.data)
                    if client.sessionEpoch() == requestStartEpoch, let code = result.businessCode {
                        _ = client.reportApiCode(code)
                        onBusinessCode?(code)
                    }
                    return result
                } catch {
                    return PlaylistWriteResult.networkError(error.localizedDescription)
                }
            }
        } catch {
            return PlaylistWriteResult.networkError(error.localizedDescription)
        }
    }

    private static func csrfFromCookie(_ cookie: String) -> String? {
        for part in cookie.split(separator: ";") {
            let seg = part.trimmingCharacters(in: .whitespaces)
            if seg.hasPrefix("__csrf=") {
                return String(seg.dropFirst("__csrf=".count))
            }
        }
        return nil
    }
}
