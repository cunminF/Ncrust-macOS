import Foundation
import Security

public enum WeapiCrypto {
    private static let aesIV = Data("0102030405060708".utf8)
    private static let presetKey = Data("0CoJUm6Qyw8W8jud".utf8)

    private static let publicKeyModulusHex =
        "00e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b7251" +
        "52b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ec" +
        "bda92557c93870114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d81" +
        "3cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"
    private static let publicKeyExponentHex = "010001"

    private static let secKeyChars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)

    private static let modulusBytes: Data = {
        guard let raw = dataFromHex(publicKeyModulusHex) else { return Data() }
        return Data(raw.drop(while: { $0 == 0 }))
    }()

    private static let rsaPublicKey: SecKey? = {
        guard let modulusData = dataFromHex(publicKeyModulusHex),
              let exponentData = dataFromHex(publicKeyExponentHex) else {
            return nil
        }
        let der = rsaPublicKeyDER(modulus: modulusData, exponent: exponentData)
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: modulusBytes.count * 8
        ]
        return SecKeyCreateWithData(der as CFData, attributes as CFDictionary, nil)
    }()

    public static func encryptParams(payloadJson: String, secKey: String) -> (params: String, encSecKey: String) {
        let keyData = Data(secKey.utf8)
        // Kotlin `aesCbcEncrypt(aesCbcEncrypt(json, PRESET_KEY), secKey)` 把第一层 Base64 文本再加密一次。
        guard let innerCipher = try? aesCBCEncrypt(data: Data(payloadJson.utf8), key: presetKey, iv: aesIV),
              let outerCipher = try? aesCBCEncrypt(data: Data(innerCipher.base64EncodedString().utf8), key: keyData, iv: aesIV) else {
            preconditionFailure("Invalid secKey length for AES-CBC: \(keyData.count)")
        }
        return (params: outerCipher.base64EncodedString(), encSecKey: rsaEncryptHex(secKey: secKey))
    }

    public static func encryptParams(payloadJson: String) -> (params: String, encSecKey: String) {
        encryptParams(payloadJson: payloadJson, secKey: randomSecKey())
    }

    public static func randomSecKey() -> String {
        var generator = SystemRandomNumberGenerator()
        var bytes = [UInt8]()
        bytes.reserveCapacity(16)
        for _ in 0..<16 {
            bytes.append(secKeyChars.randomElement(using: &generator)!)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func rsaEncryptHexViaSoftware(secKey: String) -> String {
        guard let modulus = dataFromHex(publicKeyModulusHex),
              let exponent = dataFromHex(publicKeyExponentHex) else {
            return ""
        }
        let reversed = Data(secKey.utf8.reversed())
        let result = BigIntModPow.modPow(baseBigEndian: reversed, exponentBigEndian: exponent, modulusBigEndian: modulus)
        let padded = result.count < 128 ? Data(count: 128 - result.count) + result : result
        return hexStringLowercase(padded)
    }

    private static func rsaEncryptHex(secKey: String) -> String {
        let reversed = Data(secKey.utf8.reversed())
        let keyLength = modulusBytes.count

        if let key = rsaPublicKey, reversed.count <= keyLength {
            let padded = Data(count: keyLength - reversed.count) + reversed
            var error: Unmanaged<CFError>?
            if let encrypted = SecKeyCreateEncryptedData(key, SecKeyAlgorithm.rsaEncryptionRaw, padded as CFData, &error) as Data? {
                var hex = hexStringLowercase(encrypted)
                if hex.count < keyLength * 2 {
                    hex = String(repeating: "0", count: keyLength * 2 - hex.count) + hex
                }
                return hex
            }
        }

        return rsaEncryptHexViaSoftware(secKey: secKey)
    }

    private static func rsaPublicKeyDER(modulus: Data, exponent: Data) -> Data {
        derSequence(derInteger(modulus) + derInteger(exponent))
    }

    private static func derSequence(_ content: Data) -> Data {
        derTLV(tag: 0x30, content: content)
    }

    private static func derInteger(_ value: Data) -> Data {
        var bytes = Data(value.drop(while: { $0 == 0 }))
        if bytes.isEmpty {
            bytes = Data([0])
        }
        if bytes[bytes.startIndex] & 0x80 != 0 {
            bytes = Data([0]) + bytes
        }
        return derTLV(tag: 0x02, content: bytes)
    }

    private static func derTLV(tag: UInt8, content: Data) -> Data {
        Data([tag]) + derLength(content.count) + content
    }

    private static func derLength(_ count: Int) -> Data {
        if count < 0x80 {
            return Data([UInt8(count)])
        }
        var bytes = [UInt8]()
        var remaining = count
        while remaining > 0 {
            bytes.insert(UInt8(remaining & 0xff), at: 0)
            remaining >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
}
