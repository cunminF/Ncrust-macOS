import Foundation

private struct OrderedCookieMap {
    private var order: [String] = []
    private var values: [String: String] = [:]

    var count: Int { order.count }

    subscript(key: String) -> String? { values[key] }

    mutating func put(_ key: String, _ value: String) {
        if values[key] == nil {
            order.append(key)
        }
        values[key] = value
    }

    @discardableResult
    mutating func remove(_ key: String) -> Bool {
        guard values.removeValue(forKey: key) != nil else { return false }
        order.removeAll { $0 == key }
        return true
    }

    func joinedCookieString() -> String {
        order.compactMap { key -> String? in
            guard let value = values[key] else { return nil }
            return "\(key)=\(value)"
        }.joined(separator: "; ")
    }
}

public enum CookieJar {
    public static let loginKey = "MUSIC_U"
    private static let cookieDomain = "music.163.com"

    public static func isAllowedHost(_ host: String?) -> Bool {
        guard let host else { return false }
        var normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        while normalized.hasSuffix(".") {
            normalized.removeLast()
        }
        normalized = normalized.lowercased()
        guard !normalized.isEmpty else { return false }
        return normalized == cookieDomain || normalized.hasSuffix(".\(cookieDomain)")
    }

    public static func merge(
        currentCookie: String?,
        host: String?,
        setCookieHeaders: [String],
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) -> String? {
        guard isAllowedHost(host), !setCookieHeaders.isEmpty else { return nil }
        let updates = setCookieHeaders.compactMap { parseSetCookie($0, nowMs: nowMs) }
        guard !updates.isEmpty else { return nil }

        var merged = parseCookieMap(currentCookie)
        var changed = false
        for update in updates {
            if update.deleted {
                if merged.remove(update.name) {
                    changed = true
                }
            } else {
                if merged[update.name] != update.value {
                    changed = true
                }
                merged.put(update.name, update.value)
            }
        }
        guard changed else { return nil }
        return merged.joinedCookieString()
    }

    public static func hasLoginCredential(_ cookie: String?) -> Bool {
        if let musicU = parseCookieMap(cookie)[loginKey] {
            return !musicU.isEmpty
        }
        return false
    }

    public static func shouldPersist(currentCookie: String?, mergedCookie: String) -> Bool {
        hasLoginCredential(currentCookie) || hasLoginCredential(mergedCookie)
    }

    public static func sameLoginSession(_ left: String?, _ right: String?) -> Bool {
        let leftMusicU = nonEmptyMusicU(in: left)
        let rightMusicU = nonEmptyMusicU(in: right)
        return leftMusicU == rightMusicU
    }

    public static func keyCount(_ cookie: String?) -> Int {
        parseCookieMap(cookie).count
    }

    private static func nonEmptyMusicU(in cookie: String?) -> String? {
        guard let value = parseCookieMap(cookie)[loginKey], !value.isEmpty else { return nil }
        return value
    }

    private static func splitPair(_ raw: String) -> (name: String, value: String)? {
        guard let eq = raw.firstIndex(of: "="), eq != raw.startIndex else { return nil }
        let name = String(raw[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let value = String(raw[raw.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return (name, value)
    }

    private static func parseCookieMap(_ cookie: String?) -> OrderedCookieMap {
        var map = OrderedCookieMap()
        guard let cookie else { return map }
        for part in cookie.split(separator: ";", omittingEmptySubsequences: false) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if let pair = splitPair(trimmed) {
                map.put(pair.name, pair.value)
            }
        }
        return map
    }

    private static func parseSetCookie(
        _ header: String,
        nowMs: Int64
    ) -> (name: String, value: String, deleted: Bool)? {
        let segments = header.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard let pair = splitPair(segments.first ?? "") else { return nil }

        var attributes: [String: String] = [:]
        for rawSegment in segments.dropFirst() {
            let segment = rawSegment.trimmingCharacters(in: .whitespacesAndNewlines)
            if segment.isEmpty { continue }
            if let sep = segment.firstIndex(of: "="), sep != segment.startIndex {
                let key = String(segment[..<sep]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let value = String(segment[segment.index(after: sep)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                attributes[key] = value
            } else {
                attributes[segment.lowercased()] = ""
            }
        }

        if let domain = attributes["domain"], !domain.isEmpty {
            guard isAllowedHost(domain) else { return nil }
        }

        let deleted = isDeletion(value: pair.value, attributes: attributes, nowMs: nowMs)
        return (pair.name, pair.value, deleted)
    }

    private static func isDeletion(
        value: String,
        attributes: [String: String],
        nowMs: Int64
    ) -> Bool {
        if value.isEmpty { return true }
        if let maxAgeRaw = attributes["max-age"] {
            let trimmed = maxAgeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let maxAge = Int64(trimmed) {
                return maxAge <= 0
            }
        }
        if let expires = attributes["expires"], let expiresAt = parseHttpDate(expires) {
            return expiresAt <= nowMs
        }
        return false
    }

    private static func parseHttpDate(_ raw: String) -> Int64? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        let patterns = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for pattern in patterns {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.isLenient = false
            formatter.dateFormat = pattern
            if let date = formatter.date(from: text) {
                return Int64((date.timeIntervalSince1970 * 1000).rounded())
            }
        }
        return nil
    }
}

public enum ClientIdentity {
    public static let os = "pc"
    public static let appver = "3.0.6"
    public static let osver = "10.0.19045"

    private static let identityFields: [(String, String)] = [
        ("os", os),
        ("appver", appver),
        ("osver", osver)
    ]

    public static func withIdentity(userCookie: String?, deviceId: String) -> String {
        let raw = userCookie?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = raw
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var seen: Set<String> = []
        var out: [String] = []

        for part in parts {
            let key: String
            if let eq = part.firstIndex(of: "=") {
                key = String(part[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                key = ""
            }
            if key.isEmpty { continue }
            let lower = key.lowercased()
            seen.insert(lower)

            switch lower {
            case "os": out.append("\(key)=\(os)")
            case "appver": out.append("\(key)=\(appver)")
            case "osver": out.append("\(key)=\(osver)")
            default: out.append(part)
            }
        }

        for (key, value) in identityFields where !seen.contains(key) {
            out.append("\(key)=\(value)")
        }
        if !seen.contains("deviceid") {
            out.append("deviceId=\(deviceId)")
        }
        return out.joined(separator: "; ")
    }
}

public enum QrLoginProtocol {
    public static let unikeyPath = "/api/login/qrcode/unikey"
    public static let clientLoginPath = "/api/login/qrcode/client/login"

    private static let qrContentPrefix = "https://music.163.com/login?codekey="
    private static let unreserved: Set<UInt8> = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()".utf8
    )
    private static let upperHex: [Character] = Array("0123456789ABCDEF")
    private static let lowerHex: [Character] = Array("0123456789abcdef")

    public static func pcHeader(
        deviceId: String,
        nowMs: Int64,
        requestSuffix: Int
    ) -> [(String, String)] {
        [
            ("osver", "Microsoft-Windows-10-Professional-build-19045-64bit"),
            ("deviceId", deviceId),
            ("os", "pc"),
            ("appver", "3.1.17.204416"),
            ("versioncode", "140"),
            ("mobilename", ""),
            ("buildver", String(nowMs / 1000)),
            ("resolution", "1920x1080"),
            ("__csrf", ""),
            ("channel", "netease"),
            ("requestId", "\(nowMs)_\(paddedSuffix(requestSuffix))")
        ]
    }

    public static func osxHeader(
        deviceId: String,
        csrf: String,
        musicU: String?,
        musicA: String?,
        nowMs: Int64,
        requestSuffix: Int
    ) -> [(String, String)] {
        var header: [(String, String)] = [
            ("osver", "15.5"),
            ("deviceId", deviceId),
            ("os", "osx"),
            ("appver", "3.1.10.5100"),
            ("versioncode", "140"),
            ("mobilename", ""),
            ("buildver", String(nowMs / 1000)),
            ("resolution", "1920x1080"),
            ("__csrf", csrf),
            ("channel", "netease"),
            ("requestId", "\(nowMs)_\(paddedSuffix(requestSuffix))")
        ]
        if let musicU, !musicU.isEmpty {
            header.append(("MUSIC_U", musicU))
        }
        if let musicA, !musicA.isEmpty {
            header.append(("MUSIC_A", musicA))
        }
        return header
    }

    public static func cookieHeader(_ header: [(String, String)]) -> String {
        header.map { "\(encodeComponent($0.0))=\(encodeComponent($0.1))" }.joined(separator: "; ")
    }

    public static func encodeComponent(_ value: String) -> String {
        var out = String()
        out.reserveCapacity(value.utf8.count)
        for byte in value.utf8 {
            if unreserved.contains(byte) {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append("%")
                out.append(upperHex[Int(byte >> 4)])
                out.append(upperHex[Int(byte & 0x0F)])
            }
        }
        return out
    }

    public static func qrContent(unikey: String) -> String {
        qrContentPrefix + unikey
    }

    public static func sessionCookie(fromSetCookies setCookies: [String]) -> String? {
        var jar = OrderedCookieMap()
        for line in setCookies {
            let pair: String
            if let semi = line.firstIndex(of: ";") {
                pair = String(line[..<semi]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                pair = line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { continue }
            let value = String(pair[pair.index(after: eq)...])
            if value.isEmpty { continue }
            let name = String(pair[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            jar.put(name, value)
        }
        guard let musicU = jar["MUSIC_U"], !musicU.isEmpty else { return nil }
        return jar.joinedCookieString()
    }

    public static func unikeyEnvelopeJSON(
        deviceId: String,
        nowMs: Int64,
        requestSuffix: Int
    ) -> (cookie: String, payloadJson: String) {
        let header = pcHeader(deviceId: deviceId, nowMs: nowMs, requestSuffix: requestSuffix)
        let payload = "{\"type\":3,\"e_r\":false,\"header\":\(headerJSON(header))}"
        return (cookie: cookieHeader(header), payloadJson: payload)
    }

    public static func clientLoginEnvelopeJSON(
        unikey: String,
        deviceId: String,
        nowMs: Int64,
        requestSuffix: Int
    ) -> (cookie: String, payloadJson: String) {
        let header = pcHeader(deviceId: deviceId, nowMs: nowMs, requestSuffix: requestSuffix)
        let payload = "{\"key\":\(quoteJSON(unikey)),\"type\":3,\"e_r\":false,\"header\":\(headerJSON(header))}"
        return (cookie: cookieHeader(header), payloadJson: payload)
    }

    public static func osxEnvelopeJSON(
        logsJsonString: String,
        deviceId: String,
        csrf: String,
        musicU: String?,
        musicA: String?,
        nowMs: Int64,
        requestSuffix: Int
    ) -> (cookie: String, payloadJson: String) {
        let header = osxHeader(
            deviceId: deviceId,
            csrf: csrf,
            musicU: musicU,
            musicA: musicA,
            nowMs: nowMs,
            requestSuffix: requestSuffix
        )
        let payload = "{\"logs\":\(quoteJSON(logsJsonString)),\"e_r\":false,\"header\":\(headerJSON(header))}"
        return (cookie: cookieHeader(header), payloadJson: payload)
    }

    private static func headerJSON(_ header: [(String, String)]) -> String {
        let body = header.map { "\(quoteJSON($0.0)):\(quoteJSON($0.1))" }.joined(separator: ",")
        return "{\(body)}"
    }

    private static func paddedSuffix(_ suffix: Int) -> String {
        let raw = String(suffix)
        if raw.count >= 4 { return raw }
        return String(repeating: "0", count: 4 - raw.count) + raw
    }

    static func quoteJSON(_ string: String) -> String {
        var out = String()
        out.reserveCapacity(string.count + 2)
        out.append("\"")
        var previous: UInt32 = 0
        for scalar in string.unicodeScalars {
            let value = scalar.value
            switch value {
            case 0x22, 0x5C:
                out.append("\\")
                out.append(Character(scalar))
            case 0x2F:
                if previous == 0x3C { out.append("\\") }
                out.append("/")
            case 0x08:
                out.append("\\b")
            case 0x09:
                out.append("\\t")
            case 0x0A:
                out.append("\\n")
            case 0x0C:
                out.append("\\f")
            case 0x0D:
                out.append("\\r")
            default:
                if value < 0x20 || (value >= 0x80 && value < 0xA0) || (value >= 0x2000 && value < 0x2100) {
                    out.append("\\u")
                    out.append(lowerHex[Int((value >> 12) & 0xF)])
                    out.append(lowerHex[Int((value >> 8) & 0xF)])
                    out.append(lowerHex[Int((value >> 4) & 0xF)])
                    out.append(lowerHex[Int(value & 0xF)])
                } else {
                    out.append(Character(scalar))
                }
            }
            previous = value
        }
        out.append("\"")
        return out
    }
}
