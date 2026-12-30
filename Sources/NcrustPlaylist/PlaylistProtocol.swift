import Foundation
import NcrustCore

public enum PlaylistWriteKind: String, Equatable, Sendable {
    case success
    case duplicate
    case rateLimited
    case illegalRequest
    case failure
    case networkError
}

public struct PlaylistWriteResult: Equatable, Sendable {
    public var kind: PlaylistWriteKind
    public var businessCode: Int?
    public var message: String
    public var httpCode: Int
    public var createdPlaylistId: Int64?
    public var bodyData: Data?

    public init(
        kind: PlaylistWriteKind,
        businessCode: Int?,
        message: String = "",
        httpCode: Int = 200,
        createdPlaylistId: Int64? = nil,
        bodyData: Data? = nil
    ) {
        self.kind = kind
        self.businessCode = businessCode
        self.message = message
        self.httpCode = httpCode
        self.createdPlaylistId = createdPlaylistId
        self.bodyData = bodyData
    }

    public static let duplicate = PlaylistWriteResult(kind: .duplicate, businessCode: 502, httpCode: 200)
    public static let rateLimited = PlaylistWriteResult(kind: .rateLimited, businessCode: 405, httpCode: 200)
    public static let illegalRequest = PlaylistWriteResult(kind: .illegalRequest, businessCode: 403, httpCode: 200)

    public static func success(createdPlaylistId: Int64? = nil, bodyData: Data? = nil) -> PlaylistWriteResult {
        PlaylistWriteResult(kind: .success, businessCode: 200, httpCode: 200, createdPlaylistId: createdPlaylistId, bodyData: bodyData)
    }

    public static func failure(code: Int, message: String, httpCode: Int = 200) -> PlaylistWriteResult {
        PlaylistWriteResult(kind: .failure, businessCode: code, message: message, httpCode: httpCode)
    }

    public static func networkError(_ message: String) -> PlaylistWriteResult {
        PlaylistWriteResult(kind: .networkError, businessCode: nil, message: message, httpCode: -1)
    }
}

public enum PlaylistProtocol {
    public static let privacyPublic = 0
    public static let privacyPrivate = 10
    public static let trackBatch = 500
    public static let minWriteIntervalMs: Int64 = 2_000

    /// `op` 只允许代码内这三个字面量：服务端会把任何未知非 add/del/update 的值当成删除执行。
    private static let opAdd = "add"
    private static let opRemove = "del"
    private static let opReorder = "update"

    private static func trackIdsJSON(_ ids: [Int64]) -> String {
        "[" + ids.map(String.init).joined(separator: ",") + "]"
    }

    public static func addSongsPayload(playlistId: Int64, songIds: [Int64]) -> [String: String] {
        [
            "op": opAdd,
            "pid": String(playlistId),
            "trackIds": trackIdsJSON(songIds),
            "imme": "true"
        ]
    }

    public static func removeSongsPayload(playlistId: Int64, songIds: [Int64]) -> [String: String] {
        [
            "op": opRemove,
            "pid": String(playlistId),
            "trackIds": trackIdsJSON(songIds),
            "imme": "true"
        ]
    }

    /// 逐字段对齐官方 I3()：不带引号的 Long 数组，imme/ex 为 "false"，固定 5 个键。
    public static func reorderSongsPayload(playlistId: Int64, orderedIds: [Int64]) -> [String: String] {
        [
            "op": opReorder,
            "pid": String(playlistId),
            "trackIds": trackIdsJSON(orderedIds),
            "imme": "false",
            "ex": "false"
        ]
    }

    public static func privacyPayload(playlistId: Int64, privacy: Int) -> [String: String] {
        ["id": String(playlistId), "privacy": String(privacy)]
    }

    /// 校验命令并映射固定端点与表单；非法命令返回 nil，绝不透传外部 op。
    public static func requestFor(command: PlaylistCommand) -> (path: String, payload: [String: String])? {
        let needsDraft = command.action == .create || command.action == .name
            || command.action == .description || command.action == .privacy
        if needsDraft && command.draft?.valid != true { return nil }
        if command.action != .create && command.playlistId <= 0 { return nil }
        if command.action == .add || command.action == .remove {
            if command.songIds.isEmpty || command.songIds.count > trackBatch || command.songIds.contains(where: { $0 <= 0 }) {
                return nil
            }
        }
        if command.action == .reorder {
            if command.songIds.isEmpty || command.songIds.contains(where: { $0 <= 0 })
                || Set(command.songIds).count != command.songIds.count {
                return nil
            }
        }

        let id = String(command.playlistId)
        let draft = command.draft
        switch command.action {
        case .create:
            guard let draft else { return nil }
            return ("/eapi/playlist/create", [
                "name": draft.trimmedName,
                "privacy": String(draft.privacy),
                "type": "NORMAL",
                "subType": "NORMAL"
            ])
        case .add:
            return ("/eapi/playlist/manipulate/tracks", addSongsPayload(playlistId: command.playlistId, songIds: command.songIds))
        case .remove:
            return ("/eapi/playlist/manipulate/tracks", removeSongsPayload(playlistId: command.playlistId, songIds: command.songIds))
        case .reorder:
            return ("/eapi/playlist/manipulate/tracks", reorderSongsPayload(playlistId: command.playlistId, orderedIds: command.songIds))
        case .name:
            guard let draft else { return nil }
            return ("/eapi/playlist/update/name", ["id": id, "name": draft.trimmedName])
        case .description:
            guard let draft else { return nil }
            return ("/eapi/playlist/desc/update", ["id": id, "desc": draft.description])
        case .privacy:
            guard let draft else { return nil }
            return ("/eapi/playlist/update/privacy", privacyPayload(playlistId: command.playlistId, privacy: draft.privacy))
        case .delete:
            return ("/eapi/playlist/delete", ["pid": id])
        case .subscribe:
            return ("/eapi/playlist/subscribe", ["id": id])
        case .unsubscribe:
            return ("/eapi/playlist/unsubscribe", ["id": id])
        }
    }

    /// HTTP 状态与 body.code 分开判断：非 2xx 即使 body.code=200 也不放行；502 只在 add 语义下由协调层解释。
    public static func parseWriteResponse(httpCode: Int, data: Data?) -> PlaylistWriteResult {
        guard (200..<300).contains(httpCode) else {
            return .failure(code: -httpCode, message: "HTTP \(httpCode)", httpCode: httpCode)
        }
        guard let data, !data.isEmpty,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return .failure(code: -1, message: "空响应（可能加密或网络异常）", httpCode: httpCode)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return .failure(code: -1, message: "响应不是有效 JSON", httpCode: httpCode)
        }
        let code = plInt(obj["code"], fallback: -1)
        let messageRaw = plString(obj["message"]) ?? ""
        let message = !messageRaw.isEmpty ? messageRaw : (plString(obj["msg"]) ?? "")

        var createdId: Int64? = nil
        let directId = plInt64(obj["id"], fallback: 0)
        if directId > 0 {
            createdId = directId
        } else if let playlist = obj["playlist"] as? [String: Any] {
            let nestedId = plInt64(playlist["id"], fallback: 0)
            if nestedId > 0 { createdId = nestedId }
        }

        switch code {
        case 200:
            return PlaylistWriteResult(kind: .success, businessCode: 200, message: message, httpCode: httpCode, createdPlaylistId: createdId, bodyData: data)
        case 502:
            return PlaylistWriteResult(kind: .duplicate, businessCode: 502, message: message, httpCode: httpCode, bodyData: data)
        case 405:
            return PlaylistWriteResult(kind: .rateLimited, businessCode: 405, message: message, httpCode: httpCode, bodyData: data)
        case 403:
            return PlaylistWriteResult(kind: .illegalRequest, businessCode: 403, message: message, httpCode: httpCode, bodyData: data)
        default:
            return PlaylistWriteResult(kind: .failure, businessCode: code, message: message.isEmpty ? "unknown" : message, httpCode: httpCode, bodyData: data)
        }
    }

    /// 对齐 PlaylistReadApi.parseInfo：trackCount/specialType/privacy 缺失时给 -1，避免缺字段被当成完整快照。
    public static func parseInfo(_ value: [String: Any]) -> PlaylistSummary {
        let creator = value["creator"] as? [String: Any]
        return PlaylistSummary(
            id: plInt64(value["id"], fallback: 0),
            name: plString(value["name"]) ?? "",
            coverUrl: plString(value["coverImgUrl"]) ?? "",
            trackCount: plInt(value["trackCount"], fallback: -1),
            creatorName: plString(creator?["nickname"]),
            creatorUserId: plInt64(creator?["userId"], fallback: 0),
            specialType: plInt(value["specialType"], fallback: -1),
            privacy: plInt(value["privacy"], fallback: -1),
            subscribed: plBool(value["subscribed"], fallback: false),
            description: plString(value["description"]) ?? ""
        )
    }

    public static func parseSnapshot(_ value: [String: Any]) -> PlaylistSnapshot {
        let info = parseInfo(value)
        let rawArray = value["trackIds"] as? [Any]
        var rawIds: [Int64] = []
        if let rawArray {
            for entry in rawArray {
                if let dict = entry as? [String: Any] {
                    rawIds.append(plInt64(dict["id"], fallback: 0))
                } else {
                    rawIds.append(plInt64(entry, fallback: 0))
                }
            }
        }
        let complete = rawArray != nil
            && info.trackCount >= 0
            && rawIds.count == info.trackCount
            && rawIds.allSatisfy { $0 > 0 }
            && Set(rawIds).count == rawIds.count
        return PlaylistSnapshot(
            info: info,
            description: info.description,
            trackIds: plUniquePreservingOrder(rawIds.filter { $0 > 0 }),
            idsComplete: complete
        )
    }
}

func plString(_ value: Any?) -> String? {
    if let s = value as? String { return s }
    if let n = value as? NSNumber, !plIsBooleanObject(n) { return n.stringValue }
    return nil
}

/// Darwin 上 JSONSerialization 的 NSNumber(0/1) 在 Swift `is Bool` 下会被误判为布尔；
/// 用 CoreFoundation 类型 ID 严格区分布尔对象与数值对象。
func plIsBooleanObject(_ value: Any?) -> Bool {
    guard let num = value as? NSNumber else { return value is Bool }
    return CFGetTypeID(num) == CFBooleanGetTypeID()
}

func plInt(_ value: Any?, fallback: Int) -> Int {
    if let n = value as? NSNumber, !plIsBooleanObject(n) { return n.intValue }
    if let s = value as? String, let v = Int(s) { return v }
    return fallback
}

func plInt64(_ value: Any?, fallback: Int64 = 0) -> Int64 {
    if let n = value as? NSNumber, !plIsBooleanObject(n) { return n.int64Value }
    if let s = value as? String, let v = Int64(s) { return v }
    return fallback
}

func plBool(_ value: Any?, fallback: Bool) -> Bool {
    if let b = value as? Bool { return b }
    if let n = value as? NSNumber { return n.intValue != 0 }
    return fallback
}
