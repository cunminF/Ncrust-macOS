import Foundation
import CoreFoundation

enum DomainJSONValue {
    static func isNullOrMissing(_ raw: Any?) -> Bool {
        guard let raw else { return true }
        return raw is NSNull
    }

    static func isBooleanNumber(_ num: NSNumber) -> Bool {
        CFGetTypeID(num) == CFBooleanGetTypeID()
    }

    static func optInt(_ dict: [String: Any], _ key: String, default defaultValue: Int) -> Int {
        guard let raw = dict[key], !(raw is NSNull) else { return defaultValue }
        if let num = raw as? NSNumber, !isBooleanNumber(num) {
            return num.intValue
        }
        if let str = raw as? String, let value = Int(str) {
            return value
        }
        return defaultValue
    }

    static func optNullableInt(_ dict: [String: Any], _ key: String) -> Int? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let num = raw as? NSNumber, !isBooleanNumber(num) {
            return num.intValue
        }
        if let str = raw as? String {
            return Int(str)
        }
        return nil
    }

    static func optNullableInt64(_ dict: [String: Any], _ key: String) -> Int64? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        if let num = raw as? NSNumber, !isBooleanNumber(num) {
            return num.int64Value
        }
        if let str = raw as? String {
            return Int64(str)
        }
        return nil
    }

    static func optBool(_ dict: [String: Any], _ key: String, default defaultValue: Bool) -> Bool {
        guard let raw = dict[key], !(raw is NSNull) else { return defaultValue }
        if let num = raw as? NSNumber, isBooleanNumber(num) {
            return num.boolValue
        }
        if let str = raw as? String {
            return str.lowercased() == "true"
        }
        return defaultValue
    }

    static func optStringOrNull(_ dict: [String: Any], _ key: String) -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        let value: String
        if let str = raw as? String {
            value = str
        } else if let num = raw as? NSNumber, !isBooleanNumber(num) {
            value = num.stringValue
        } else {
            return nil
        }
        return (!value.isEmpty && value != "null") ? value : nil
    }

    static func optPlainString(_ dict: [String: Any], _ key: String) -> String? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return raw as? String
    }

    static func optObject(_ dict: [String: Any], _ key: String) -> [String: Any]? {
        guard let raw = dict[key], !(raw is NSNull) else { return nil }
        return raw as? [String: Any]
    }
}

public enum EntitlementReason: String, Codable, Equatable {
    case vip = "vip"
    case album = "album"
    case login = "login"
    case copyright = "copyright"
    case unknown = "unknown"
}

public struct FreeTrialInfo: Equatable, Codable {
    public var start: Int?
    public var end: Int?

    public init(start: Int? = nil, end: Int? = nil) {
        self.start = start
        self.end = end
    }
}

public struct FreeTrialPrivilege: Equatable, Codable {
    public var resConsumable: Bool?
    public var userConsumable: Bool?
    public var cannotListenReason: Int?
    public var freeLimitTagType: String?

    public init(
        resConsumable: Bool? = nil,
        userConsumable: Bool? = nil,
        cannotListenReason: Int? = nil,
        freeLimitTagType: String? = nil
    ) {
        self.resConsumable = resConsumable
        self.userConsumable = userConsumable
        self.cannotListenReason = cannotListenReason
        self.freeLimitTagType = freeLimitTagType
    }
}

public struct PlaybackItem: Equatable, Codable {
    public var url: String?
    public var code: Int?
    public var level: String?
    public var fee: Int?
    public var freeTrialInfo: FreeTrialInfo?
    public var freeTrialPrivilege: FreeTrialPrivilege?

    public init(
        url: String? = nil,
        code: Int? = nil,
        level: String? = nil,
        fee: Int? = nil,
        freeTrialInfo: FreeTrialInfo? = nil,
        freeTrialPrivilege: FreeTrialPrivilege? = nil
    ) {
        self.url = url
        self.code = code
        self.level = level
        self.fee = fee
        self.freeTrialInfo = freeTrialInfo
        self.freeTrialPrivilege = freeTrialPrivilege
    }

    public init(dictionary: [String: Any]) {
        if let trial = DomainJSONValue.optObject(dictionary, "freeTrialInfo") {
            self.freeTrialInfo = FreeTrialInfo(
                start: DomainJSONValue.optInt(trial, "start", default: 0),
                end: DomainJSONValue.optInt(trial, "end", default: 0)
            )
        } else {
            self.freeTrialInfo = nil
        }
        if let tp = DomainJSONValue.optObject(dictionary, "freeTrialPrivilege") {
            self.freeTrialPrivilege = FreeTrialPrivilege(
                resConsumable: DomainJSONValue.optBool(tp, "resConsumable", default: false),
                userConsumable: DomainJSONValue.optBool(tp, "userConsumable", default: false),
                cannotListenReason: DomainJSONValue.isNullOrMissing(tp["cannotListenReason"])
                    ? nil
                    : DomainJSONValue.optInt(tp, "cannotListenReason", default: 0),
                freeLimitTagType: DomainJSONValue.optStringOrNull(tp, "freeLimitTagType")
            )
        } else {
            self.freeTrialPrivilege = nil
        }
        self.url = DomainJSONValue.optStringOrNull(dictionary, "url")
        self.code = DomainJSONValue.optInt(dictionary, "code", default: 200)
        self.level = DomainJSONValue.optStringOrNull(dictionary, "level")
        self.fee = DomainJSONValue.optInt(dictionary, "fee", default: 0)
    }
}

public enum PlaybackEntitlement: Equatable {
    case full(capped: Bool, cappedTo: String?, cappedReason: EntitlementReason?)
    case trial(seconds: Int, reason: EntitlementReason)
    case unavailable(reason: EntitlementReason)
}

public func classifyPlayback(
    requestedLevel: String,
    sessionValid: Bool,
    item: PlaybackItem?,
    privilege: SongPrivilege?
) -> PlaybackEntitlement {
    guard let item else { return .unavailable(reason: .unknown) }

    let fee = privilege?.fee ?? item.fee

    if let url = item.url, !url.isEmpty {
        if let trial = item.freeTrialInfo {
            let seconds = max(0, (trial.end ?? 0) - (trial.start ?? 0))
            let reason: EntitlementReason
            if fee == 4 {
                reason = .album
            } else if !sessionValid {
                reason = .login
            } else {
                reason = .vip
            }
            return .trial(seconds: seconds, reason: reason)
        }
        let requestIdx = QualityLadder.indexOf(requestedLevel)
        let actualIdx = QualityLadder.indexOf(item.level)
        let capped = requestIdx >= 0 && actualIdx >= 0 && actualIdx < requestIdx
        return .full(
            capped: capped,
            cappedTo: capped ? item.level : nil,
            cappedReason: capped ? (sessionValid ? .vip : .login) : nil
        )
    }

    let reason: EntitlementReason
    if (privilege?.st ?? 0) < 0 {
        reason = .copyright
    } else if fee == 4 {
        reason = .album
    } else if fee == 1 {
        reason = sessionValid ? .vip : .login
    } else {
        reason = .unknown
    }
    return .unavailable(reason: reason)
}
