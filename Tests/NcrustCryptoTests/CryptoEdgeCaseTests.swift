import CommonCrypto
import Compression
import Foundation
import XCTest
@testable import NcrustCrypto

final class CryptoEdgeCaseTests: XCTestCase {
    private func aesEcbHelper(_ data: Data, key: Data, encrypt: Bool) throws -> Data {
        try aesECBCrypt(data: data, key: key, encrypt: encrypt)
    }

    private func encryptSingleBlockRaw(_ block: Data, key: Data) -> Data {
        precondition(block.count == 16)
        var out = Data(count: 16)
        var moved = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            block.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBuf.baseAddress,
                        key.count,
                        nil,
                        inBuf.baseAddress,
                        16,
                        outBuf.baseAddress,
                        16,
                        &moved
                    )
                }
            }
        }
        precondition(status == kCCSuccess && moved == 16)
        return out
    }

    private func aesCbcDecryptHelper(_ data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var moved = 0
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            data.count,
                            outBuf.baseAddress,
                            capacity,
                            &moved
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return out.prefix(moved)
    }

    func testEapiOnlyRewritesPathNotQuery() throws {
        let pathOnly = EapiCrypto.encryptParams(url: "/eapi/radio/like", payloadJson: "{\"a\":1}")
        let fullWithTrickyQuery = EapiCrypto.encryptParams(
            url: "https://interface.music.163.com/eapi/radio/like?redirect=/eapi/other&x=/api/y#frag/eapi/z",
            payloadJson: "{\"a\":1}"
        )
        XCTAssertEqual(pathOnly, fullWithTrickyQuery)

        let relativeWithQuery = EapiCrypto.encryptParams(
            url: "/eapi/radio/like?next=/eapi/playlist",
            payloadJson: "{\"a\":1}"
        )
        XCTAssertEqual(pathOnly, relativeWithQuery)
    }

    func testEapiDecryptTrimsOnlyTrailingWhitespaceAndReturnsEmptyOnFailure() throws {
        let key = Data("e82ckenh8dichen8".utf8)
        let original = " {\"code\":200,\"text\":\"中文\"}\r\n "
        let encrypted = try aesEcbHelper(Data(original.utf8), key: key, encrypt: true)
        let decrypted = EapiCrypto.decryptResponse(encrypted.base64EncodedString())
        XCTAssertEqual(decrypted, " {\"code\":200,\"text\":\"中文\"}")

        XCTAssertEqual(EapiCrypto.decryptResponse(""), "")
        XCTAssertEqual(EapiCrypto.decryptResponse("not base64!!"), "")
        XCTAssertEqual(EapiCrypto.decryptResponse("Zm9v"), "")
        // Last plaintext byte 0x20 (> 16 block size) is guaranteed-invalid PKCS7 padding.
        let invalidPadBlock = Data([UInt8](repeating: 0x01, count: 15) + [0x20])
        let badPadding = encryptSingleBlockRaw(invalidPadBlock, key: key).base64EncodedString()
        XCTAssertEqual(EapiCrypto.decryptResponse(badPadding), "")
    }

    func testWeapiRoundTripAndSoftwareRsaFallback() throws {
        let iv = Data("0102030405060708".utf8)
        let preset = Data("0CoJUm6Qyw8W8jud".utf8)
        let fixtureURL = try SpecFixturePaths.fileURL(relativePath: "crypto/weapi.json", from: #filePath)
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as! [[String: Any]]

        for entry in cases {
            let input = entry["input"] as! [String: Any]
            let expect = entry["expect"] as! [String: Any]
            let json = input["payloadJson"] as! String
            let secKey = input["secKey"] as! String
            let result = WeapiCrypto.encryptParams(payloadJson: json, secKey: secKey)

            let softwareHex = WeapiCrypto.rsaEncryptHexViaSoftware(secKey: secKey)
            XCTAssertEqual(softwareHex, expect["encSecKey"] as! String, "software modPow fallback mismatch")

            guard let outer = Data(base64Encoded: result.params),
                  let innerBase64Data = aesCbcDecryptHelper(outer, key: Data(secKey.utf8), iv: iv),
                  let inner = Data(base64Encoded: innerBase64Data),
                  let plain = aesCbcDecryptHelper(inner, key: preset, iv: iv) else {
                XCTFail("failed to decrypt weapi roundtrip for \(entry["id"] as? String ?? "")")
                continue
            }
            XCTAssertEqual(String(data: plain, encoding: .utf8), json)
        }

        let randomResult = WeapiCrypto.encryptParams(payloadJson: "{\"hello\":\"world\"}")
        XCTAssertFalse(randomResult.params.isEmpty)
        XCTAssertNotNil(Data(base64Encoded: randomResult.params))
        XCTAssertEqual(randomResult.encSecKey.count, 256)
        XCTAssertTrue(randomResult.encSecKey.allSatisfy { $0.isHexDigit && (!$0.isUppercase) })

        var generatedKeys = Set<String>()
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        for _ in 0..<32 {
            let key = WeapiCrypto.randomSecKey()
            XCTAssertEqual(key.count, 16)
            XCTAssertTrue(key.allSatisfy { allowed.contains($0) })
            generatedKeys.insert(key)
        }
        XCTAssertEqual(generatedKeys.count, 32)
    }

    func testXeapiStructsAndBase64Helpers() throws {
        let ks = XeapiCrypto.KeyState(publicKey: "pk", version: "42", sk: "sk", nextUpdateTime: 1_803_882_269_000)
        let encoded = try JSONEncoder().encode(ks)
        let decoded = try JSONDecoder().decode(XeapiCrypto.KeyState.self, from: encoded)
        XCTAssertEqual(decoded, ks)

        XCTAssertEqual(XeapiCrypto.Session(id: "a", key: "b"), XeapiCrypto.Session(id: "a", key: "b"))

        let rng1 = XeapiCrypto.randomRng()
        let rng2 = XeapiCrypto.randomRng()
        XCTAssertEqual(rng1.dynamicKey.count, 16)
        XCTAssertEqual(rng1.midRandom.count, 16)
        XCTAssertEqual(rng1.ephemeralPrivate.count, 32)
        XCTAssertEqual(rng1.iv.count, 12)
        XCTAssertNotEqual(rng1.dynamicKey, rng2.dynamicKey)
        XCTAssertNotEqual(rng1.ephemeralPrivate, rng2.ephemeralPrivate)

        let raw = Data((0..<255).map { UInt8($0) })
        XCTAssertEqual(XeapiCrypto.base64Encode(raw), raw.base64EncodedString())
        let urlSafeNoPad = XeapiCrypto.base64Encode(raw, urlSafe: true, pad: false)
        XCTAssertFalse(urlSafeNoPad.contains("="))
        XCTAssertFalse(urlSafeNoPad.contains("+"))
        XCTAssertFalse(urlSafeNoPad.contains("/"))
        XCTAssertEqual(try XeapiCrypto.base64Decode(urlSafeNoPad), raw)
        XCTAssertEqual(try XeapiCrypto.base64Decode("  " + raw.base64EncodedString() + "\r\n="), raw)
        XCTAssertThrowsError(try XeapiCrypto.base64Decode("abc!")) { error in
            XCTAssertEqual(error as? XeapiCrypto.CryptoError, .invalidBase64Character("!"))
        }

        let rand0 = Data([0x10] + Array(repeating: UInt8(0x55), count: 15))
        let ct = Data([UInt8](0..<10))
        let ctBytes = Array(ct)
        let expectedXor = ctBytes.indices.map { ctBytes[$0] ^ ( $0 == 0 ? 0x10 : 0x55 ) }
        let rot0 = XeapiCrypto.midTransform(ct, random16: rand0)
        XCTAssertEqual(Array(rot0.prefix(16)), [UInt8](rand0))
        XCTAssertEqual(Array(rot0.dropFirst(16)), expectedXor)

        let single = XeapiCrypto.midTransform(Data([0x01]), random16: rand0)
        XCTAssertEqual(single.count, 17)
        XCTAssertEqual(single.last, 0x01 ^ 0x10)

        let empty = XeapiCrypto.midTransform(Data(), random16: rand0)
        XCTAssertEqual(empty, rand0)

        XCTAssertEqual(XeapiCrypto.buildPlaintext([]), "{\"queryString\":\"e_r=true\"}")
        XCTAssertEqual(XeapiCrypto.buildPlaintext([("e_r", "true")]), "{\"queryString\":\"e_r=true\"}")
    }

    func testXeapiGunzipWithOptionalHeaderFlags() throws {
        let original = String(repeating: "中文测试 code=200 playlistId=6936573734 ", count: 8000)
        let source = [UInt8](original.utf8)
        var compressed = [UInt8](repeating: 0, count: source.count + 4096)
        let compCapacity = compressed.count
        let compressedCount = source.withUnsafeBufferPointer { srcPtr in
            compressed.withUnsafeMutableBufferPointer { dstPtr in
                compression_encode_buffer(dstPtr.baseAddress!, compCapacity, srcPtr.baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        XCTAssertGreaterThan(compressedCount, 0)

        // Build a gzip stream exercising FEXTRA | FNAME | FCOMMENT | FHCRC.
        var gzip = Data([0x1f, 0x8b, 8, 0x04 | 0x08 | 0x10 | 0x02, 0, 0, 0, 0, 0, 255])
        let extra: [UInt8] = [3, 0, 0xaa, 0xbb, 0xcc]
        gzip.append(contentsOf: extra)
        gzip.append(contentsOf: Array("payload.json".utf8) + [0])
        gzip.append(contentsOf: Array("optional comment".utf8) + [0])
        gzip.append(contentsOf: [0x12, 0x34]) // FHCRC (not checked by inflater)
        gzip.append(contentsOf: compressed[0..<compressedCount])
        // CRC32 of `source` so strict trailer checks pass.
        var crc: UInt32 = 0xffffffff
        for byte in source {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (0xedb88320 ^ (crc >> 1)) : (crc >> 1)
            }
        }
        crc ^= 0xffffffff
        let crcLE = [UInt8(crc & 0xff), UInt8((crc >> 8) & 0xff), UInt8((crc >> 16) & 0xff), UInt8((crc >> 24) & 0xff)]
        gzip.append(contentsOf: crcLE)
        let size32 = UInt32(source.count)
        gzip.append(contentsOf: [UInt8(size32 & 0xff), UInt8((size32 >> 8) & 0xff), UInt8((size32 >> 16) & 0xff), UInt8((size32 >> 24) & 0xff)])

        let key = Data("e82ckenh8dichen8".utf8)
        let encrypted = try aesEcbHelper(gzip, key: key, encrypt: true)
        let decrypted = try XeapiCrypto.decryptResponse(encrypted)
        XCTAssertEqual(decrypted, original)

        let invalidPad = encryptSingleBlockRaw(Data([UInt8](repeating: 0x01, count: 15) + [0x20]), key: key)
        XCTAssertThrowsError(try XeapiCrypto.decryptResponse(invalidPad))
        XCTAssertThrowsError(try XeapiCrypto.decryptResponse(Data(repeating: 0x42, count: 15)))
        XCTAssertThrowsError(try XeapiCrypto.decryptResponse(Data()))

        // Valid AES but garbage gzip payload must throw.
        var brokenGzip = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        brokenGzip.append(contentsOf: Array(repeating: UInt8(0xff), count: 20))
        brokenGzip.append(contentsOf: Array(repeating: UInt8(0), count: 8))
        let brokenEncrypted = try aesEcbHelper(brokenGzip, key: key, encrypt: true)
        XCTAssertThrowsError(try XeapiCrypto.decryptResponse(brokenEncrypted))

        // Valid deflate body but wrong trailer CRC32 must also throw.
        var badCRCGzip = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3])
        badCRCGzip.append(contentsOf: compressed[0..<compressedCount])
        badCRCGzip.append(contentsOf: [0xde, 0xad, 0xbe, 0xef])
        let size32Bad = UInt32(source.count)
        badCRCGzip.append(contentsOf: [UInt8(size32Bad & 0xff), UInt8((size32Bad >> 8) & 0xff), UInt8((size32Bad >> 16) & 0xff), UInt8((size32Bad >> 24) & 0xff)])
        let badCRCEncrypted = try aesEcbHelper(badCRCGzip, key: key, encrypt: true)
        XCTAssertThrowsError(try XeapiCrypto.decryptResponse(badCRCEncrypted))
    }
}
