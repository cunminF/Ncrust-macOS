import Foundation
import NcrustCore

public enum PlaylistAction: String, Codable, CaseIterable, Sendable {
    case create = "CREATE"
    case add = "ADD"
    case remove = "REMOVE"
    case reorder = "REORDER"
    case name = "NAME"
    case description = "DESCRIPTION"
    case privacy = "PRIVACY"
    case delete = "DELETE"
    case subscribe = "SUBSCRIBE"
    case unsubscribe = "UNSUBSCRIBE"

    public var displayName: String {
        switch self {
        case .create: return "新建歌单"
        case .add: return "添加歌曲"
        case .remove: return "移除歌曲"
        case .reorder: return "调整顺序"
        case .name: return "修改名称"
        case .description: return "修改简介"
        case .privacy: return "修改可见性"
        case .delete: return "删除歌单"
        case .subscribe: return "收藏歌单"
        case .unsubscribe: return "取消收藏歌单"
        }
    }
}

public enum PlaylistProblem: String, Codable, Sendable {
    case login = "LOGIN"
    case permission = "PERMISSION"
    case rateLimit = "RATE_LIMIT"
    case network = "NETWORK"
    case rejected = "REJECTED"
    case incomplete = "INCOMPLETE"
    case accountChanged = "ACCOUNT_CHANGED"
    case invalid = "INVALID"

    public var displayText: String {
        switch self {
        case .login:
            return "未登录或登录已失效，请重新登录后再操作"
        case .permission:
            return "无权限执行此操作（只能管理本人自建普通歌单；也可能缺少客户端身份 Cookie 或 CSRF）"
        case .rateLimit:
            return "操作过于频繁（405），请稍后再试。客户端不会自动重试"
        case .network:
            return "网络异常，请求结果未知"
        case .rejected:
            return "服务端未接受该操作"
        case .incomplete:
            return "歌单曲目或本人歌单列表读取不完整，无法确认结果"
        case .accountChanged:
            return "操作过程中登录账号已变更，已停止旧账号后续写入"
        case .invalid:
            return "提交内容不符合校验或安全规则（如名称长度、批次上限或排序集合不一致）"
        }
    }
}

public enum PlaylistOutcome: String, Codable, Sendable {
    case confirmed = "CONFIRMED"
    case pending = "PENDING"
    case partial = "PARTIAL"
    case failed = "FAILED"

    public var displayName: String {
        switch self {
        case .confirmed: return "已确认"
        case .pending: return "待确认"
        case .partial: return "部分完成"
        case .failed: return "失败"
        }
    }
}

public struct PlaylistDraft: Equatable, Codable, Sendable {
    public static let privacyPublic = 0
    public static let privacyPrivate = 10

    public var name: String
    public var description: String
    public var privacy: Int

    public init(name: String, description: String = "", privacy: Int = PlaylistDraft.privacyPrivate) {
        self.name = name
        self.description = description
        self.privacy = privacy
    }

    public static let defaultNew = PlaylistDraft(name: "", description: "", privacy: privacyPrivate)

    public var valid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && name.utf16.count <= 40
            && description.utf16.count <= 1000
            && (privacy == PlaylistDraft.privacyPublic || privacy == PlaylistDraft.privacyPrivate)
    }

    public var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct PlaylistSnapshot: Equatable, Sendable {
    public var info: PlaylistSummary
    public var description: String
    public var trackIds: [Int64]
    public var idsComplete: Bool

    public init(info: PlaylistSummary, description: String, trackIds: [Int64], idsComplete: Bool) {
        self.info = info
        self.description = description
        self.trackIds = trackIds
        self.idsComplete = idsComplete
    }
}

public struct PlaylistCollection: Equatable, Sendable {
    public var items: [PlaylistSummary]
    public var complete: Bool

    public init(items: [PlaylistSummary], complete: Bool) {
        self.items = items
        self.complete = complete
    }

    public static let empty = PlaylistCollection(items: [], complete: false)
}

public struct PlaylistResult: Equatable, Sendable {
    public var outcome: PlaylistOutcome
    public var playlistId: Int64?
    public var snapshot: PlaylistSnapshot?
    public var confirmedIds: Set<Int64>
    public var unresolvedIds: Set<Int64>
    public var problem: PlaylistProblem?
    public var confirmedFields: Set<PlaylistAction>
    public var backupFile: URL?

    public init(
        outcome: PlaylistOutcome,
        playlistId: Int64? = nil,
        snapshot: PlaylistSnapshot? = nil,
        confirmedIds: Set<Int64> = [],
        unresolvedIds: Set<Int64> = [],
        problem: PlaylistProblem? = nil,
        confirmedFields: Set<PlaylistAction> = [],
        backupFile: URL? = nil
    ) {
        self.outcome = outcome
        self.playlistId = playlistId
        self.snapshot = snapshot
        self.confirmedIds = confirmedIds
        self.unresolvedIds = unresolvedIds
        self.problem = problem
        self.confirmedFields = confirmedFields
        self.backupFile = backupFile
    }
}

public struct PlaylistCommand: Equatable, Sendable {
    public var action: PlaylistAction
    public var playlistId: Int64
    public var draft: PlaylistDraft?
    public var songIds: [Int64]

    public init(action: PlaylistAction, playlistId: Int64 = 0, draft: PlaylistDraft? = nil, songIds: [Int64] = []) {
        self.action = action
        self.playlistId = playlistId
        self.draft = draft
        self.songIds = songIds
    }
}

public struct PlaylistRequestError: Error, Equatable {
    public let problem: PlaylistProblem
    public init(problem: PlaylistProblem) { self.problem = problem }
}

func plUniquePreservingOrder(_ ids: [Int64]) -> [Int64] {
    var seen = Set<Int64>()
    var out: [Int64] = []
    for id in ids where seen.insert(id).inserted {
        out.append(id)
    }
    return out
}
