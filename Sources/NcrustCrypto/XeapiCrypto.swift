import CryptoKit
import Foundation

public enum XeapiCrypto {
    public struct KeyState: Equatable, Codable {
        public var publicKey: String
        public var version: String
        public var sk: String
        public var nextUpdateTime: Int64

        public init(publicKey: String, version: String, sk: String, nextUpdateTime: Int64) {
            self.publicKey = publicKey
            self.version = version
            self.sk = sk
            self.nextUpdateTime = nextUpdateTime
        }
    }

    public struct Session: Equatable {
        public var id: String
        public var key: String

        public init(id: String, key: String) {
            self.id = id
            self.key = key
        }
    }

    public struct Rng {
        public var dynamicKey: Data
        public var midRandom: Data
        public var ephemeralPrivate: Data
        public var iv: Data

        public init(dynamicKey: Data, midRandom: Data, ephemeralPrivate: Data, iv: Data) {
            self.dynamicKey = dynamicKey
            self.midRandom = midRandom
            self.ephemeralPrivate = ephemeralPrivate
            self.iv = iv
        }
    }

    public struct EncryptedRequest {
        public var plaintext: String
        public var c: String
        public var s: String
        public var r: String
        public var body: String

        public init(plaintext: String, c: String, s: String, r: String, body: String) {
            self.plaintext = plaintext
            self.c = c
            self.s = s
            self.r = r
            self.body = body
        }
    }

    public enum CryptoError: Error, Equatable {
        case invalidBase64Character(Character)
        case invalidKeyLength(expected: Int, actual: Int)
        case invalidIVLength(actual: Int)
        case aesCryptFailed
        case keyAgreementFailed
        case gzipDecompressionFailed
        case invalidUTF8
    }

    private static let staticKey = dataFromHex("ab1d5a430f6bb04a3f01e81ddd72bd916d5ce591248ac128714806d7f8fb1b84")!
    private static let signKey = "mUHCwVNWJbunMqAHf5MImuirT6plvs6VSFW62MGHstFQxhBGdEoIhLItH3djc4+FB/OKty3+lL2rGeoFBpVe5g=="
    private static let eapiKey = Data("e82ckenh8dichen8".utf8)

    private static let b64Std = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")
    private static let b64URL = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

    public static func randomRng() -> Rng {
        Rng(
            dynamicKey: secureRandomData(count: 16),
            midRandom: secureRandomData(count: 16),
            ephemeralPrivate: secureRandomData(count: 32),
            iv: secureRandomData(count: 12)
        )
    }

    public static func sign(timestamp: String, nonce: String) -> String {
        let mac = hmacSHA256(key: Data(signKey.utf8), message: Data((timestamp + nonce).utf8))
        return base64Encode(mac)
    }

    public static func decryptPublicKey(_ base64: String) throws -> String {
        let encrypted = try base64Decode(base64)
        let plain = try aesEcb(key: staticKey, data: encrypted, decrypt: true)
        guard let text = String(data: plain, encoding: .utf8) else {
            throw CryptoError.invalidUTF8
        }
        return text
    }

    public static func formEncode(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(javaFormEncodeComponent($0.0))=\(javaFormEncodeComponent($0.1))" }.joined(separator: "&")
    }

    public static func buildPlaintext(_ pairs: [(String, String)]) -> String {
        let body = formEncode(pairs.filter { $0.0 != "e_r" })
        let content = body.isEmpty ? "" : "\"content\":\"\(body)\","
        return "{\(content)\"queryString\":\"e_r=true\"}"
    }

    public static func midTransform(_ ciphertext: Data, random16: Data) -> Data {
        precondition(random16.count == 16, "mid random must be 16 bytes, got \(random16.count)")
        let r = [UInt8](random16)
        let input = [UInt8](ciphertext)
        var xored = [UInt8](repeating: 0, count: input.count)
        for i in input.indices {
            xored[i] = input[i] ^ r[i & 0x0f]
        }
        let rot = xored.isEmpty ? 0 : (Int(r[0]) & 0x0f) % xored.count
        var out = Data(r)
        if rot < xored.count {
            out.append(contentsOf: xored[rot..<xored.count])
        }
        if rot > 0 {
            out.append(contentsOf: xored[0..<rot])
        }
        return out
    }

    public static func x25519(privateKeyRaw: Data, peerPublicRaw: Data) throws -> Data {
        guard privateKeyRaw.count == 32 else {
            throw CryptoError.invalidKeyLength(expected: 32, actual: privateKeyRaw.count)
        }
        guard peerPublicRaw.count == 32 else {
            throw CryptoError.invalidKeyLength(expected: 32, actual: peerPublicRaw.count)
        }
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyRaw)
        let peerKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicRaw)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peerKey)
        return secret.withUnsafeBytes { Data($0) }
    }

    public static func x25519PublicFromPrivate(_ privateKeyRaw: Data) throws -> Data {
        guard privateKeyRaw.count == 32 else {
            throw CryptoError.invalidKeyLength(expected: 32, actual: privateKeyRaw.count)
        }
        let privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKeyRaw)
        return privateKey.publicKey.rawRepresentation
    }

    public static func deriveAesKey(sharedSecret: Data, ephemeralPublic: Data) -> Data {
        let ikm = sharedSecret.isEmpty ? Data(count: 32) : sharedSecret
        let prk = hmacSHA256(key: Data(count: 32), message: ikm)
        var info = ephemeralPublic
        info.append(1)
        return hmacSHA256(key: prk, message: info).prefix(16)
    }

    public static func encryptS(
        dynamicKey: Data,
        publicKeyBase64: String,
        sk: String,
        os: String,
        ephemeralPrivate: Data,
        iv: Data
    ) throws -> Data {
        guard iv.count == 12 else { throw CryptoError.invalidIVLength(actual: iv.count) }
        let peerPublic = try base64Decode(publicKeyBase64)
        guard peerPublic.count == 32 else {
            throw CryptoError.invalidKeyLength(expected: 32, actual: peerPublic.count)
        }
        let ephemeralPublic = try x25519PublicFromPrivate(ephemeralPrivate)
        let shared = try x25519(privateKeyRaw: ephemeralPrivate, peerPublicRaw: peerPublic)
        let aesKey = deriveAesKey(sharedSecret: shared, ephemeralPublic: ephemeralPublic)
        let plaintext = Data("\(base64Encode(dynamicKey))|\(os)|\(sk)".utf8)

        let sealedBox = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: aesKey),
            nonce: try AES.GCM.Nonce(data: iv)
        )
        var out = Data()
        out.append(ephemeralPublic)
        out.append(iv)
        out.append(sealedBox.ciphertext)
        out.append(sealedBox.tag)
        return out
    }

    public static func encryptRequest(
        pairs: [(String, String)],
        keyState: KeyState,
        os: String,
        session: Session?,
        rng: Rng
    ) -> EncryptedRequest {
        let dynamicKey = session.map { Data($0.key.utf8) } ?? rng.dynamicKey
        precondition(dynamicKey.count == 16 || dynamicKey.count == 24 || dynamicKey.count == 32, "Invalid AES key length: \(dynamicKey.count)")

        let plaintext = buildPlaintext(pairs)
        let inner = try! aesEcb(key: staticKey, data: Data(plaintext.utf8), decrypt: false)
        let cData = try! aesEcb(key: dynamicKey, data: midTransform(inner, random16: rng.midRandom), decrypt: false)
        let c = base64Encode(cData, urlSafe: true, pad: false)

        let sData = try! encryptS(
            dynamicKey: dynamicKey,
            publicKeyBase64: keyState.publicKey,
            sk: keyState.sk,
            os: os,
            ephemeralPrivate: rng.ephemeralPrivate,
            iv: rng.iv
        )
        let s = base64Encode(sData)

        let rPlaintext = Data("\(keyState.version)|\(session?.id ?? "")".utf8)
        let rData = try! aesEcb(key: staticKey, data: rPlaintext, decrypt: false)
        let r = base64Encode(rData)

        let body = formEncode([("C", c), ("S", s), ("R", r)])
        return EncryptedRequest(plaintext: plaintext, c: c, s: s, r: r, body: body)
    }

    public static func decryptResponse(_ data: Data) throws -> String {
        let decrypted = try aesEcb(key: eapiKey, data: data, decrypt: true)
        let plain: Data
        if decrypted.count >= 2, decrypted[decrypted.startIndex] == 0x1f, decrypted[decrypted.startIndex + 1] == 0x8b {
            do {
                plain = try gunzipData(decrypted)
            } catch {
                throw CryptoError.gzipDecompressionFailed
            }
        } else {
            plain = decrypted
        }
        return String(decoding: plain, as: UTF8.self)
    }

    public static func base64Encode(_ data: Data, urlSafe: Bool = false, pad: Bool = true) -> String {
        let table = urlSafe ? b64URL : b64Std
        let bytes = [UInt8](data)
        var out = [Character]()
        out.reserveCapacity((bytes.count + 2) / 3 * 4)
        var i = 0
        while i + 2 < bytes.count {
            let n = (Int(bytes[i]) << 16) | (Int(bytes[i + 1]) << 8) | Int(bytes[i + 2])
            out.append(table[(n >> 18) & 63])
            out.append(table[(n >> 12) & 63])
            out.append(table[(n >> 6) & 63])
            out.append(table[n & 63])
            i += 3
        }
        switch bytes.count - i {
        case 1:
            let n = Int(bytes[i]) << 16
            out.append(table[(n >> 18) & 63])
            out.append(table[(n >> 12) & 63])
            if pad {
                out.append("=")
                out.append("=")
            }
        case 2:
            let n = (Int(bytes[i]) << 16) | (Int(bytes[i + 1]) << 8)
            out.append(table[(n >> 18) & 63])
            out.append(table[(n >> 12) & 63])
            out.append(table[(n >> 6) & 63])
            if pad {
                out.append("=")
            }
        default:
            break
        }
        return String(out)
    }

    public static func base64Decode(_ text: String) throws -> Data {
        var out = Data()
        out.reserveCapacity(text.utf8.count * 3 / 4 + 3)
        var buffer = 0
        var bits = 0
        for scalar in text.unicodeScalars {
            let value: Int
            switch scalar.value {
            case 65...90: value = Int(scalar.value - 65)
            case 97...122: value = Int(scalar.value - 97) + 26
            case 48...57: value = Int(scalar.value - 48) + 52
            case 43, 45: value = 62
            case 47, 95: value = 63
            case 61, 10, 13, 32, 9: continue
            default: throw CryptoError.invalidBase64Character(Character(scalar))
            }
            buffer = ((buffer & 0xff) << 6) | value
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8((buffer >> bits) & 0xff))
            }
        }
        return out
    }

    private static func aesEcb(key: Data, data: Data, decrypt: Bool) throws -> Data {
        do {
            return try aesECBCrypt(data: data, key: key, encrypt: !decrypt)
        } catch {
            throw CryptoError.aesCryptFailed
        }
    }
}
