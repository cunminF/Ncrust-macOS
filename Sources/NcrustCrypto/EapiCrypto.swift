import Foundation

public enum EapiCrypto {
    private static let aesKey = Data("e82ckenh8dichen8".utf8)
    private static let magicPrefix = "nobody"
    private static let magicSuffix = "md5forencrypt"
    private static let separator = "-36cd479b6b5-"

    public static func encryptParams(url: String, payloadJson: String) -> String {
        let rawPath = resolvePath(url)
        let urlPath = rawPath.replacingOccurrences(of: "/eapi/", with: "/api/")
        let signStr = "\(magicPrefix)\(urlPath)use\(payloadJson)\(magicSuffix)"
        let digest = md5HexLowercase(signStr)
        let paramsStr = "\(urlPath)\(separator)\(payloadJson)\(separator)\(digest)"
        guard let encrypted = try? aesECBCrypt(data: Data(paramsStr.utf8), key: aesKey, encrypt: true) else {
            return ""
        }
        return hexStringLowercase(encrypted)
    }

    public static func decryptResponse(_ base64: String) -> String {
        guard !base64.isEmpty, let bytes = Data(base64Encoded: base64), !bytes.isEmpty, bytes.count % 16 == 0 else {
            return ""
        }
        guard let decrypted = try? aesECBCrypt(data: bytes, key: aesKey, encrypt: false) else {
            return ""
        }
        var raw = [UInt8](decrypted)
        while let last = raw.last, last == 0x0d || last == 0x0a || last == 0x20 {
            raw.removeLast()
        }
        return String(decoding: raw, as: UTF8.self)
    }

    private static func resolvePath(_ url: String) -> String {
        if let components = URLComponents(string: url),
           components.scheme != nil || url.hasPrefix("/") {
            return components.percentEncodedPath
        }
        var s = url
        if let hashIndex = s.firstIndex(of: "#") {
            s = String(s[..<hashIndex])
        }
        if let queryIndex = s.firstIndex(of: "?") {
            s = String(s[..<queryIndex])
        }
        if let schemeRange = s.range(of: "://") {
            let afterAuthority = s[schemeRange.upperBound...]
            if let slashIndex = afterAuthority.firstIndex(of: "/") {
                return String(afterAuthority[slashIndex...])
            }
            return ""
        }
        return s
    }
}
