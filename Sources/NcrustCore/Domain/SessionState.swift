import Foundation

public enum SessionState: Equatable {
    case unknown
    case loggedOut
    case expired
    case valid(userId: Int64, nickname: String, avatarUrl: String, vip: VipState)

    public var stateName: String {
        switch self {
        case .unknown: return "unknown"
        case .loggedOut: return "logged-out"
        case .expired: return "expired"
        case .valid: return "valid"
        }
    }

    public var isValid: Bool {
        if case .valid = self { return true }
        return false
    }

    public var userId: Int64? {
        if case .valid(let userId, _, _, _) = self { return userId }
        return nil
    }

    public var nickname: String? {
        if case .valid(_, let nickname, _, _) = self { return nickname }
        return nil
    }

    public var avatarUrl: String? {
        if case .valid(_, _, let avatarUrl, _) = self { return avatarUrl }
        return nil
    }

    public var vip: VipState {
        if case .valid(_, _, _, let vip) = self { return vip }
        return .unknown
    }

    public func updatingVip(_ vip: VipState) -> SessionState {
        if case .valid(let userId, let nickname, let avatarUrl, _) = self {
            return .valid(userId: userId, nickname: nickname, avatarUrl: avatarUrl, vip: vip)
        }
        return self
    }
}

public struct AccountInfo: Equatable, Codable {
    public var id: Int64?
    public var userName: String?
    public var avatarUrl: String?

    public init(id: Int64? = nil, userName: String? = nil, avatarUrl: String? = nil) {
        self.id = id
        self.userName = userName
        self.avatarUrl = avatarUrl
    }

    public init(dictionary: [String: Any]) {
        self.id = DomainJSONValue.optNullableInt64(dictionary, "id")
        self.userName = DomainJSONValue.optPlainString(dictionary, "userName")
        self.avatarUrl = DomainJSONValue.optPlainString(dictionary, "avatarUrl")
    }
}

public struct ProfileInfo: Equatable, Codable {
    public var userId: Int64?
    public var nickname: String?
    public var avatarUrl: String?

    public init(userId: Int64? = nil, nickname: String? = nil, avatarUrl: String? = nil) {
        self.userId = userId
        self.nickname = nickname
        self.avatarUrl = avatarUrl
    }

    public init(dictionary: [String: Any]) {
        self.userId = DomainJSONValue.optNullableInt64(dictionary, "userId")
        self.nickname = DomainJSONValue.optPlainString(dictionary, "nickname")
        self.avatarUrl = DomainJSONValue.optPlainString(dictionary, "avatarUrl")
    }
}

public struct AccountGetResponse: Equatable, Codable {
    public var code: Int?
    public var account: AccountInfo?
    public var profile: ProfileInfo?

    public init(code: Int? = nil, account: AccountInfo? = nil, profile: ProfileInfo? = nil) {
        self.code = code
        self.account = account
        self.profile = profile
    }

    public init(dictionary: [String: Any]) {
        self.code = DomainJSONValue.optNullableInt(dictionary, "code")
        self.account = DomainJSONValue.optObject(dictionary, "account").map(AccountInfo.init(dictionary:))
        self.profile = DomainJSONValue.optObject(dictionary, "profile").map(ProfileInfo.init(dictionary:))
    }
}

public func deriveSession(
    hasCookie: Bool,
    accountGet: [String: Any]?,
    otherApiCode: Int? = nil
) -> SessionState {
    deriveSession(
        hasCookie: hasCookie,
        accountGetResponse: accountGet.map(AccountGetResponse.init(dictionary:)),
        otherApiCode: otherApiCode
    )
}

public func deriveSession(
    hasCookie: Bool,
    accountGetResponse: AccountGetResponse?,
    otherApiCode: Int? = nil
) -> SessionState {
    if otherApiCode == 301 { return .expired }
    guard let accountGetResponse, accountGetResponse.code == 200 else { return .unknown }
    if let account = accountGetResponse.account, let profile = accountGetResponse.profile {
        return .valid(
            userId: profile.userId ?? account.id ?? 0,
            nickname: profile.nickname ?? account.userName ?? "",
            avatarUrl: profile.avatarUrl ?? account.avatarUrl ?? "",
            vip: .unknown
        )
    }
    return hasCookie ? .expired : .loggedOut
}
