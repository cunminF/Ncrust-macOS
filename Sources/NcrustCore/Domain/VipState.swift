import Foundation

public enum VipKind: String, Codable, Equatable {
    case svip = "svip"
    case vip = "vip"
    case package = "package"
}

public enum VipState: Equatable {
    case active(kind: VipKind, expireAt: Int64)
    case lapsed(kind: VipKind, expireAt: Int64)
    case none
    case unknown

    public var stateName: String {
        switch self {
        case .active: return "active"
        case .lapsed: return "lapsed"
        case .none: return "none"
        case .unknown: return "unknown"
        }
    }

    public var kind: VipKind? {
        switch self {
        case .active(let kind, _), .lapsed(let kind, _): return kind
        case .none, .unknown: return nil
        }
    }

    public var expireAt: Int64? {
        switch self {
        case .active(_, let expireAt), .lapsed(_, let expireAt): return expireAt
        case .none, .unknown: return nil
        }
    }
}

public struct VipEntry: Equatable, Codable {
    public var vipCode: Int?
    public var expireTime: Int64?

    public init(vipCode: Int? = nil, expireTime: Int64? = nil) {
        self.vipCode = vipCode
        self.expireTime = expireTime
    }

    public init(dictionary: [String: Any]) {
        self.vipCode = DomainJSONValue.optNullableInt(dictionary, "vipCode")
        self.expireTime = DomainJSONValue.optNullableInt64(dictionary, "expireTime")
    }
}

public struct VipInfoData: Equatable, Codable {
    public var now: Int64?
    public var associator: VipEntry?
    public var musicPackage: VipEntry?
    public var redplus: VipEntry?

    public init(
        now: Int64? = nil,
        associator: VipEntry? = nil,
        musicPackage: VipEntry? = nil,
        redplus: VipEntry? = nil
    ) {
        self.now = now
        self.associator = associator
        self.musicPackage = musicPackage
        self.redplus = redplus
    }

    public init(dictionary: [String: Any]) {
        self.now = DomainJSONValue.optNullableInt64(dictionary, "now")
        self.associator = DomainJSONValue.optObject(dictionary, "associator").map(VipEntry.init(dictionary:))
        self.musicPackage = DomainJSONValue.optObject(dictionary, "musicPackage").map(VipEntry.init(dictionary:))
        self.redplus = DomainJSONValue.optObject(dictionary, "redplus").map(VipEntry.init(dictionary:))
    }
}

public struct VipInfoResponse: Equatable, Codable {
    public var code: Int?
    public var data: VipInfoData?

    public init(code: Int? = nil, data: VipInfoData? = nil) {
        self.code = code
        self.data = data
    }

    public init(dictionary: [String: Any]) {
        self.code = DomainJSONValue.optNullableInt(dictionary, "code")
        self.data = DomainJSONValue.optObject(dictionary, "data").map(VipInfoData.init(dictionary:))
    }
}

public func deriveVip(
    _ response: VipInfoResponse?,
    localNow: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
) -> VipState {
    guard let response, response.code == 200, let data = response.data else {
        return .unknown
    }
    let now = data.now ?? localNow
    let candidates: [(VipKind, VipEntry?)] = [
        (.svip, data.redplus),
        (.vip, data.associator),
        (.package, data.musicPackage)
    ]

    for (kind, entry) in candidates {
        let expire = entry?.expireTime ?? 0
        if expire > now {
            return .active(kind: kind, expireAt: expire)
        }
    }

    let positiveExpires = candidates.compactMap { $0.1?.expireTime }.filter { $0 > 0 }
    guard let latest = positiveExpires.max() else { return .none }
    let kind = candidates.first { ($0.1?.expireTime ?? 0) == latest }?.0 ?? .vip
    return .lapsed(kind: kind, expireAt: latest)
}

public func deriveVip(
    response dictionary: [String: Any]?,
    localNow: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
) -> VipState {
    deriveVip(dictionary.map(VipInfoResponse.init(dictionary:)), localNow: localNow)
}

public func deriveVip(
    dictionary: [String: Any]?,
    localNow: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
) -> VipState {
    deriveVip(dictionary.map(VipInfoResponse.init(dictionary:)), localNow: localNow)
}

public func deriveVip(
    _ response: [String: Any]?,
    localNow: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
) -> VipState {
    deriveVip(response.map(VipInfoResponse.init(dictionary:)), localNow: localNow)
}
