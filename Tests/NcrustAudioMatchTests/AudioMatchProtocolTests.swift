import XCTest
import Foundation
@testable import NcrustAudioMatch

final class AudioMatchProtocolTests: XCTestCase {
    func testDurationsAreRestrictedToSupportedOptions() throws {
        XCTAssertEqual(try AudioMatchProtocol.expectedSampleCount(3), 24000)
        XCTAssertEqual(try AudioMatchProtocol.expectedSampleCount(6), 48000)
        XCTAssertThrowsError(try AudioMatchProtocol.expectedSampleCount(5)) { error in
            XCTAssertEqual(error as? MatchDurationError, .unsupported(5))
        }
        for bad in [0, 1, -3, 12] {
            XCTAssertThrowsError(try AudioMatchProtocol.expectedSampleCount(bad)) { error in
                XCTAssertEqual(error as? MatchDurationError, .unsupported(bad))
            }
        }
        XCTAssertEqual(matchSampleRate, 8000)
        XCTAssertEqual(defaultMatchDurationSeconds, 3)
        XCTAssertEqual(supportedMatchDurations, [3, 6])
    }

    func testSilenceDetectionSeparatesNoiseFloorFromMusic() {
        XCTAssertTrue(AudioMatchProtocol.isSilentInput([Float](repeating: 0, count: 24000)))
        let sine = (0..<24000).map { i -> Float in
            Float(0.08 * sin(2 * Double.pi * 440 * Double(i) / 8000.0))
        }
        XCTAssertFalse(AudioMatchProtocol.isSilentInput(sine))
        XCTAssertTrue(AudioMatchProtocol.isSilentInput([]))
    }

    func testParseReadsCandidatesAndDedupesBySongId() throws {
        let body = """
        {
          "code": 200,
          "data": {
            "result": [
              {"startTime": 40000, "song": {"id": 108779, "name": "江南 (Live)", "artists": [{"name": "林俊杰"}], "album": {"name": "Live"}}},
              {"startTime": 40100, "song": {"id": 108779, "name": "江南 (Live)", "ar": [{"name": "林俊杰"}], "al": {"name": "Live"}}},
              {"startTime": 1200, "song": {"id": 108914, "name": "江南", "ar": [{"name": "林俊杰"}], "al": {"name": "第二天堂"}}}
            ]
          }
        }
        """
        let out = try AudioMatchProtocol.parseMatchResponse(body)
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out[0].songId, 108779)
        XCTAssertEqual(out[0].startTimeMs, 40000)
        XCTAssertEqual(out[0].artistText, "林俊杰")
        XCTAssertEqual(out[0].title, "江南 (Live)")
        XCTAssertEqual(out[0].albumText, "Live")
        XCTAssertEqual(out[1].title, "江南")
        XCTAssertEqual(out[1].albumText, "第二天堂")
        XCTAssertEqual(out[1].songId, 108914)
        XCTAssertEqual(out[1].artistText, "林俊杰")
        XCTAssertEqual(out[1].startTimeMs, 1200)
    }

    func testNon200ThrowsServiceException() {
        XCTAssertThrowsError(try AudioMatchProtocol.parseMatchResponse("{\"code\":301}")) { error in
            XCTAssertEqual(error as? AudioMatchServiceError, AudioMatchServiceError(serviceCode: 301))
            XCTAssertEqual((error as? AudioMatchServiceError)?.serviceCode, 301)
        }
        XCTAssertThrowsError(try AudioMatchProtocol.parseMatchResponse("{\"code\":400,\"data\":{}}")) { error in
            XCTAssertEqual((error as? AudioMatchServiceError)?.serviceCode, 400)
        }
        XCTAssertThrowsError(try AudioMatchProtocol.parseMatchResponse("not json"))
    }

    func testEmptyResultParsesToEmptyList() throws {
        XCTAssertTrue(try AudioMatchProtocol.parseMatchResponse("{\"code\":200,\"data\":{\"result\":null}}").isEmpty)
        XCTAssertTrue(try AudioMatchProtocol.parseMatchResponse("{\"code\":200,\"data\":{}}").isEmpty)
        XCTAssertTrue(try AudioMatchProtocol.parseMatchResponse("{\"code\":200,\"data\":null}").isEmpty)
        XCTAssertTrue(try AudioMatchProtocol.parseMatchResponse("{\"code\":200}").isEmpty)
    }

    func testParseCompatibilityMultiArtistDedupAndCap() throws {
        var items: [[String: Any]] = []
        for i in 0..<8 {
            items.append([
                "startTime": i == 0 ? -50 : (1000 + i),
                "song": [
                    "id": i < 2 ? 777 : (1000 + i),
                    "name": "歌\(i)",
                    "ar": [["name": "甲"], ["name": ""], ["name": "  "], ["name": "乙"]],
                    "al": ["name": "专辑\(i)"]
                ]
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: ["code": 200, "data": ["result": items]])
        let text = String(data: data, encoding: .utf8)!
        let out = try AudioMatchProtocol.parseMatchResponse(text)
        XCTAssertEqual(out.count, 5, "与安卓一致最多返回前 5 个有效去重候选")
        XCTAssertEqual(out[0].songId, 777)
        XCTAssertEqual(out[0].startTimeMs, 0, "负 startTime 收敛到 0")
        XCTAssertEqual(out[0].artistText, "甲、乙")
        XCTAssertEqual(out.map(\.songId), [777, 1002, 1003, 1004, 1005])
    }

    func testBuildMatchURLEncodesPlusSlashEquals() throws {
        let fingerprint = "ab+cd/efGH==/++//=="
        let url = try AudioMatchProtocol.buildMatchURL(fingerprint: fingerprint, durationSeconds: 3)
        let abs = url.absoluteString
        XCTAssertTrue(abs.hasPrefix("https://interface.music.163.com/api/music/audio/match?"))
        XCTAssertTrue(abs.contains("%2B"), "rawdata 中的 + 必须编码为 %2B，实际 URL: \(abs)")
        XCTAssertTrue(abs.contains("%2F"), "rawdata 中的 / 必须编码为 %2F，实际 URL: \(abs)")
        XCTAssertTrue(abs.contains("%3D"), "rawdata 中的 = 必须编码为 %3D，实际 URL: \(abs)")

        guard let rawRange = abs.range(of: "rawdata=") else {
            return XCTFail("URL 缺少 rawdata 参数")
        }
        let afterRaw = abs[rawRange.upperBound...]
        let rawValue = String(afterRaw.prefix(while: { $0 != "&" }))
        XCTAssertFalse(rawValue.contains("+"), "rawdata 参数值中不得出现裸 +")
        XCTAssertFalse(rawValue.contains("/"), "rawdata 参数值中不得出现裸 /")
        XCTAssertFalse(rawValue.contains("="), "rawdata 参数值中不得出现裸 =")
        XCTAssertTrue(rawValue.contains("%2B"))
        XCTAssertTrue(rawValue.contains("%2F"))
        XCTAssertTrue(rawValue.contains("%3D"))

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(query["algorithmCode"], "shazam_v2")
        XCTAssertEqual(query["duration"], "3")
        XCTAssertEqual(query["sessionId"], "0123456789abcdef")
        XCTAssertEqual(query["times"], "1")
        XCTAssertEqual(query["decrypt"], "1")
        XCTAssertEqual(query["rawdata"], fingerprint, "query 解析回来后必须与原始 Base64 指纹完全一致")

        let url6 = try AudioMatchProtocol.buildMatchURL(fingerprint: fingerprint, durationSeconds: 6)
        let comps6 = URLComponents(url: url6, resolvingAgainstBaseURL: false)!
        XCTAssertTrue(comps6.queryItems?.contains { $0.name == "duration" && $0.value == "6" } ?? false)
        XCTAssertThrowsError(try AudioMatchProtocol.buildMatchURL(fingerprint: fingerprint, durationSeconds: 5))
    }

    func testPackSamplesBase64LittleEndianFloat32() throws {
        let fp = AudioMatchProtocol.packSamplesBase64([1.0, 0.0, -2.0])
        let data = try XCTUnwrap(Data(base64Encoded: fp))
        XCTAssertEqual(data.count, 12)
        let expected: [UInt8] = [
            0x00, 0x00, 0x80, 0x3f, // 1.0f little-endian
            0x00, 0x00, 0x00, 0x00, // 0.0f
            0x00, 0x00, 0x00, 0xc0  // -2.0f little-endian
        ]
        XCTAssertEqual([UInt8](data), expected)

        // 24,000 样本必须是 96,000 字节（Base64 无换行）
        let packed = AudioMatchProtocol.packSamplesBase64([Float](repeating: 0.25, count: 24000))
        XCTAssertFalse(packed.contains("\n"))
        XCTAssertEqual(Data(base64Encoded: packed)?.count, 24000 * 4)
    }
}
