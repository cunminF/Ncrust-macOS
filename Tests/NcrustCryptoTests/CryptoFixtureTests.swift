import Foundation
import XCTest
@testable import NcrustCrypto

enum SpecFixturePaths {
    static func fileURL(relativePath: String, from filePath: String) throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["NCRUST_SPEC_FIXTURES_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true).appendingPathComponent(relativePath)
        }
        var dir = URL(fileURLWithPath: filePath, isDirectory: false).deletingLastPathComponent()
        for _ in 0..<10 {
            var isDir: ObjCBool = false
            let marker = dir.appendingPathComponent("spec/fixtures/crypto", isDirectory: true)
            if fm.fileExists(atPath: marker.path, isDirectory: &isDir), isDir.boolValue {
                return dir.appendingPathComponent("spec/fixtures/\(relativePath)")
            }
            dir = dir.deletingLastPathComponent()
        }
        throw NSError(
            domain: "SpecFixturePaths",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "未找到共享测试夹具 spec/fixtures：请先运行 ./scripts/sync_spec.sh 从原仓库 GuitaristRin/Ncrust 拉取（本地缓存已被 .gitignore 忽略），或设置 NCRUST_SPEC_FIXTURES_DIR 指向 spec/fixtures 目录"]
        )
    }
}

final class CryptoFixtureTests: XCTestCase {
    private enum FixtureError: Error, CustomStringConvertible {
        case fixtureNotFound(String)
        case invalidShape(String)
        case missingField(String)
        case unknownKind(String)

        var description: String {
            switch self {
            case .fixtureNotFound(let path): return "fixture file not found: \(path)"
            case .invalidShape(let what): return "invalid JSON shape: \(what)"
            case .missingField(let key): return "missing or mistyped field: \(key)"
            case .unknownKind(let kind): return "unknown fixture kind: \(kind)"
            }
        }
    }

    private struct TestCase {
        let id: String
        let description: String
        let kind: String
        let input: [String: Any]
        let expect: [String: Any]

        init(raw: [String: Any]) throws {
            guard let kind = raw["kind"] as? String,
                  let input = raw["input"] as? [String: Any],
                  let expect = raw["expect"] as? [String: Any] else {
                throw FixtureError.invalidShape("test case missing kind/input/expect")
            }
            self.id = (raw["id"] as? String) ?? "<no id>"
            self.description = (raw["description"] as? String) ?? ""
            self.kind = kind
            self.input = input
            self.expect = expect
        }

        func contextLabel() -> String {
            "[\(id)] \(description)"
        }

        func inputString(_ key: String) throws -> String {
            guard let value = input[key] as? String else { throw FixtureError.missingField("input.\(key)") }
            return value
        }

        func expectString(_ key: String) throws -> String {
            guard let value = expect[key] as? String else { throw FixtureError.missingField("expect.\(key)") }
            return value
        }

        func inputDict(_ key: String) throws -> [String: Any] {
            guard let value = input[key] as? [String: Any] else { throw FixtureError.missingField("input.\(key)") }
            return value
        }

        func pairs() throws -> [(String, String)] {
            guard let rawPairs = input["pairs"] as? [[Any]] else { throw FixtureError.missingField("input.pairs") }
            return try rawPairs.map { pair in
                guard pair.count == 2, let k = pair[0] as? String, let v = pair[1] as? String else {
                    throw FixtureError.invalidShape("pair must be [String, String], got \(pair)")
                }
                return (k, v)
            }
        }
    }

    private func loadFixture(_ fileName: String) throws -> [TestCase] {
        let fileURL = try SpecFixturePaths.fileURL(relativePath: "crypto/\(fileName)", from: #filePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw FixtureError.fixtureNotFound(fileURL.path)
        }
        let data = try Data(contentsOf: fileURL)
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw FixtureError.invalidShape("\(fileName) root must be an array of objects")
        }
        return try array.map { try TestCase(raw: $0) }
    }

    private func keyState(from dict: [String: Any]) throws -> XeapiCrypto.KeyState {
        guard let publicKey = dict["publicKey"] as? String,
              let version = dict["version"] as? String,
              let sk = dict["sk"] as? String else {
            throw FixtureError.invalidShape("keyState missing publicKey/version/sk")
        }
        let nextUpdate: Int64
        if let n = dict["nextUpdateTime"] as? NSNumber {
            nextUpdate = n.int64Value
        } else {
            nextUpdate = 0
        }
        return XeapiCrypto.KeyState(publicKey: publicKey, version: version, sk: sk, nextUpdateTime: nextUpdate)
    }

    private func rng(from dict: [String: Any]) throws -> XeapiCrypto.Rng {
        guard let dynamicKey = (dict["dynamicKey"] as? String).flatMap({ try? XeapiCrypto.base64Decode($0) }),
              let midRandom = (dict["midRandom"] as? String).flatMap({ try? XeapiCrypto.base64Decode($0) }),
              let ephemeralPrivate = (dict["ephemeralPrivate"] as? String).flatMap({ try? XeapiCrypto.base64Decode($0) }),
              let iv = (dict["iv"] as? String).flatMap({ try? XeapiCrypto.base64Decode($0) }) else {
            throw FixtureError.invalidShape("rng fields must be base64 strings")
        }
        return XeapiCrypto.Rng(dynamicKey: dynamicKey, midRandom: midRandom, ephemeralPrivate: ephemeralPrivate, iv: iv)
    }

    private func runCase(_ testCase: TestCase, _ body: (TestCase) throws -> Void) {
        do {
            try body(testCase)
        } catch {
            XCTFail("\(testCase.contextLabel()) threw error: \(error)")
        }
    }

    func testEapiFixtures() throws {
        let cases = try loadFixture("eapi.json")
        XCTAssertFalse(cases.isEmpty)
        var seenKinds = Set<String>()
        for testCase in cases {
            seenKinds.insert(testCase.kind)
            runCase(testCase) { tc in
                switch tc.kind {
                case "eapi-encrypt":
                    let actual = EapiCrypto.encryptParams(
                        url: try tc.inputString("url"),
                        payloadJson: try tc.inputString("payloadJson")
                    )
                    XCTAssertEqual(actual, try tc.expectString("params"), tc.contextLabel())
                case "eapi-decrypt":
                    let actual = EapiCrypto.decryptResponse(try tc.inputString("base64"))
                    XCTAssertEqual(actual, try tc.expectString("plaintext"), tc.contextLabel())
                default:
                    throw FixtureError.unknownKind(tc.kind)
                }
            }
        }
        XCTAssertEqual(seenKinds, ["eapi-encrypt", "eapi-decrypt"])
    }

    func testWeapiFixtures() throws {
        let cases = try loadFixture("weapi.json")
        XCTAssertFalse(cases.isEmpty)
        for testCase in cases {
            runCase(testCase) { tc in
                switch tc.kind {
                case "weapi", "weapi-encrypt":
                    let result = WeapiCrypto.encryptParams(
                        payloadJson: try tc.inputString("payloadJson"),
                        secKey: try tc.inputString("secKey")
                    )
                    XCTAssertEqual(result.params, try tc.expectString("params"), tc.contextLabel() + " params")
                    XCTAssertEqual(result.encSecKey, try tc.expectString("encSecKey"), tc.contextLabel() + " encSecKey")
                default:
                    throw FixtureError.unknownKind(tc.kind)
                }
            }
        }
    }

    func testXeapiFixtures() throws {
        let cases = try loadFixture("xeapi.json")
        XCTAssertFalse(cases.isEmpty)
        var seenKinds = Set<String>()
        for testCase in cases {
            seenKinds.insert(testCase.kind)
            runCase(testCase) { tc in
                let label = tc.contextLabel()
                switch tc.kind {
                case "xeapi-sign":
                    let actual = XeapiCrypto.sign(
                        timestamp: try tc.inputString("timestamp"),
                        nonce: try tc.inputString("nonce")
                    )
                    XCTAssertEqual(actual, try tc.expectString("signature"), label)

                case "xeapi-public-key-decrypt":
                    let actual = try XeapiCrypto.decryptPublicKey(try tc.inputString("encryptedData"))
                    XCTAssertEqual(actual, try tc.expectString("plaintext"), label)

                case "xeapi-plaintext":
                    let actual = XeapiCrypto.buildPlaintext(try tc.pairs())
                    XCTAssertEqual(actual, try tc.expectString("plaintext"), label)

                case "xeapi-mid-transform":
                    let ciphertext = try XeapiCrypto.base64Decode(tc.inputString("ciphertext"))
                    let random = try XeapiCrypto.base64Decode(tc.inputString("random"))
                    let output = XeapiCrypto.midTransform(ciphertext, random16: random)
                    XCTAssertEqual(XeapiCrypto.base64Encode(output), try tc.expectString("output"), label)
                    XCTAssertEqual(try XeapiCrypto.base64Decode(tc.expectString("output")), output, label)

                case "xeapi-x25519":
                    let privateKey = try XeapiCrypto.base64Decode(tc.inputString("privateKey"))
                    let peerPublic = try XeapiCrypto.base64Decode(tc.inputString("peerPublicKey"))
                    let publicKey = try XeapiCrypto.x25519PublicFromPrivate(privateKey)
                    let shared = try XeapiCrypto.x25519(privateKeyRaw: privateKey, peerPublicRaw: peerPublic)
                    XCTAssertEqual(XeapiCrypto.base64Encode(publicKey), try tc.expectString("publicKey"), label)
                    XCTAssertEqual(XeapiCrypto.base64Encode(shared), try tc.expectString("sharedSecret"), label)

                case "xeapi-kdf":
                    let shared = try XeapiCrypto.base64Decode(tc.inputString("sharedSecret"))
                    let ephemeralPublic = try XeapiCrypto.base64Decode(tc.inputString("ephemeralPublicKey"))
                    let aesKey = XeapiCrypto.deriveAesKey(sharedSecret: shared, ephemeralPublic: ephemeralPublic)
                    XCTAssertEqual(XeapiCrypto.base64Encode(aesKey), try tc.expectString("aesKey"), label)

                case "xeapi-s":
                    let ks = try keyState(from: tc.inputDict("keyState"))
                    let sBytes = try XeapiCrypto.encryptS(
                        dynamicKey: XeapiCrypto.base64Decode(tc.inputString("dynamicKey")),
                        publicKeyBase64: ks.publicKey,
                        sk: ks.sk,
                        os: try tc.inputString("os"),
                        ephemeralPrivate: XeapiCrypto.base64Decode(tc.inputString("ephemeralPrivate")),
                        iv: XeapiCrypto.base64Decode(tc.inputString("iv"))
                    )
                    XCTAssertEqual(XeapiCrypto.base64Encode(sBytes), try tc.expectString("S"), label)

                case "xeapi-request":
                    let session: XeapiCrypto.Session?
                    if let sessionDict = tc.input["session"] as? [String: Any] {
                        guard let id = sessionDict["id"] as? String, let key = sessionDict["key"] as? String else {
                            throw FixtureError.invalidShape("session missing id/key")
                        }
                        session = XeapiCrypto.Session(id: id, key: key)
                    } else {
                        XCTAssertTrue(tc.input["session"] is NSNull, label + " session should be null or object")
                        session = nil
                    }
                    let result = XeapiCrypto.encryptRequest(
                        pairs: try tc.pairs(),
                        keyState: try keyState(from: tc.inputDict("keyState")),
                        os: try tc.inputString("os"),
                        session: session,
                        rng: try rng(from: tc.inputDict("rng"))
                    )
                    XCTAssertEqual(result.plaintext, try tc.expectString("plaintext"), label + " plaintext")
                    XCTAssertEqual(result.c, try tc.expectString("C"), label + " C")
                    XCTAssertEqual(result.s, try tc.expectString("S"), label + " S")
                    XCTAssertEqual(result.r, try tc.expectString("R"), label + " R")
                    XCTAssertEqual(result.body, try tc.expectString("body"), label + " body")

                case "xeapi-response":
                    let encrypted = try XeapiCrypto.base64Decode(tc.inputString("base64"))
                    let actual = try XeapiCrypto.decryptResponse(encrypted)
                    XCTAssertEqual(actual, try tc.expectString("plaintext"), label)

                default:
                    throw FixtureError.unknownKind(tc.kind)
                }
            }
        }
        XCTAssertEqual(seenKinds, [
            "xeapi-sign",
            "xeapi-public-key-decrypt",
            "xeapi-plaintext",
            "xeapi-mid-transform",
            "xeapi-x25519",
            "xeapi-kdf",
            "xeapi-s",
            "xeapi-request",
            "xeapi-response"
        ])
    }
}
