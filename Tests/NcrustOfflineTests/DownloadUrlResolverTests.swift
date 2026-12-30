import Foundation
import NcrustCore
import NcrustNetwork
import XCTest
@testable import NcrustOffline

private func makeResolverItem(
    url: String? = "https://cdn.test/song.flac",
    code: Int = 200,
    level: String? = "lossless",
    type: String? = "flac",
    br: Int64 = 900_000,
    size: Int64 = 192_765,
    freeTrial: Bool = false
) -> [String: Any] {
    var item: [String: Any] = [
        "id": 12345,
        "code": code,
        "br": br,
        "size": size
    ]
    if let url { item["url"] = url } else { item["url"] = NSNull() }
    if let level { item["level"] = level }
    if let type { item["type"] = type }
    if freeTrial {
        item["freeTrialInfo"] = ["start": 0, "end": 45]
    }
    return item
}

private func resolverJSONData(_ root: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: root)) ?? Data("{}".utf8)
}

private func resolverJSONReply(_ root: [String: Any], status: Int = 200) -> MockReply {
    MockReply(statusCode: status, headers: ["Content-Type": "application/json"], chunks: [resolverJSONData(root)])
}


final class DownloadUrlResolverTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    func testResolveSuccessUsesInterface3AndReturnsFields() async throws {
        MockURLProtocol.reset()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust_resolver_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = NcmAPIClient(session: makeSession(), storageDirectory: temp)
        await client.updateCookieForExplicitLogin("MUSIC_U=fake; __csrf=x")

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply([
                "code": 200,
                "data": [makeResolverItem(br: 960_000, size: 234_567)]
            ])
        }

        let resolver = DownloadUrlResolver(client: client)
        let result = await resolver.resolve(songId: 12345, privilege: SongPrivilege(st: 0, fee: 0), mode: .losslessFirst)
        guard case .success(let url, let ext, let mime, let level, let br, let size) = result else {
            return XCTFail("Expected success, got \(result)")
        }
        XCTAssertEqual(url.absoluteString, "https://cdn.test/song.flac")
        XCTAssertEqual(ext, "flac")
        XCTAssertEqual(mime, "audio/flac")
        XCTAssertEqual(level, "lossless")
        XCTAssertEqual(br, 960_000)
        XCTAssertEqual(size, 234_567)

        let eapi = MockURLProtocol.eapiRequests
        XCTAssertEqual(eapi.count, 1)
        XCTAssertEqual(eapi.first?.url?.host, "interface3.music.163.com")
        XCTAssertEqual(eapi.first?.url?.path, "/eapi/song/enhance/player/url/v1")
        XCTAssertEqual(eapi.first?.method, "POST")
        XCTAssertFalse(eapi.first?.bodyData.isEmpty ?? true)
        let bodyString = String(data: eapi.first?.bodyData ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(bodyString.contains("params="))
    }

    func testFailurePriorityTrialThenBadContainerThenNetwork() async throws {
        MockURLProtocol.reset()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust_resolver_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = NcmAPIClient(session: makeSession(), storageDirectory: temp)

        MockURLProtocol.setHandler { _, index in
            switch index {
            case 0:
                return resolverJSONReply(["code": 200, "data": [makeResolverItem(url: "https://cdn.test/trial.flac", freeTrial: true)]])
            case 1:
                return resolverJSONReply(["code": 200, "data": [makeResolverItem(type: "m4a")]])
            case 2:
                return MockReply(chunks: [], failError: URLError(.networkConnectionLost))
            default:
                return resolverJSONReply(["code": 404, "data": []])
            }
        }

        let resolver = DownloadUrlResolver(client: client)
        let result = await resolver.resolve(songId: 12345, privilege: nil, mode: .losslessFirst)
        XCTAssertEqual(result, .failure(kind: .trialOnly, detail: nil))
        XCTAssertEqual(MockURLProtocol.eapiRequests.count, 4)
    }

    func testLosslessOnlyAndContainerUnsupportedRules() async throws {
        MockURLProtocol.reset()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust_resolver_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = NcmAPIClient(session: makeSession(), storageDirectory: temp)
        let resolver = DownloadUrlResolver(client: client)

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 200, "data": [makeResolverItem(url: "https://cdn.test/song.mp3", level: "lossless", type: "mp3")]])
        }
        let onlyMp3 = await resolver.resolve(songId: 1, privilege: nil, mode: .losslessOnly)
        XCTAssertEqual(onlyMp3, .failure(kind: .qualityUnavailable, detail: nil))

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 404, "data": []])
        }
        let onlyEmpty = await resolver.resolve(songId: 1, privilege: nil, mode: .losslessOnly)
        XCTAssertEqual(onlyEmpty, .failure(kind: .qualityUnavailable, detail: nil))

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 200, "data": [makeResolverItem(url: "https://cdn.test/a.m4a", type: "m4a")]])
        }
        let m4aFirst = await resolver.resolve(songId: 1, privilege: nil, mode: .losslessFirst)
        XCTAssertEqual(m4aFirst, .failure(kind: .containerUnsupported, detail: nil))
        XCTAssertEqual(MockURLProtocol.eapiRequests.filter { $0.routeKey == "eapi" }.count, 6)
    }

    func testNetworkPriorityLadderFallbackAndCodeDetail() async throws {
        MockURLProtocol.reset()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust_resolver_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = NcmAPIClient(session: makeSession(), storageDirectory: temp)
        let resolver = DownloadUrlResolver(client: client)

        MockURLProtocol.setHandler { _, index in
            if index == 0 {
                return MockReply(chunks: [], failError: URLError(.notConnectedToInternet))
            }
            if index == 1 {
                return resolverJSONReply([
                    "code": 200,
                    "data": [makeResolverItem(url: "https://cdn.test/exhigh.mp3", level: nil, type: "mp3", br: 320_000, size: 54_492)]
                ])
            }
            return resolverJSONReply(["code": 500, "data": []])
        }
        let fallback = await resolver.resolve(songId: 9, privilege: nil, mode: .losslessFirst)
        guard case .success(_, let ext, let mime, let level, let br, _) = fallback else {
            return XCTFail("Expected fallback success, got \(fallback)")
        }
        XCTAssertEqual(ext, "mp3")
        XCTAssertEqual(mime, "audio/mpeg")
        XCTAssertEqual(level, "exhigh")
        XCTAssertEqual(br, 320_000)
        XCTAssertEqual(MockURLProtocol.eapiRequests.count, 2)

        MockURLProtocol.setHandler { _, _ in
            MockReply(chunks: [], failError: URLError(.timedOut))
        }
        let allNetFail = await resolver.resolve(songId: 9, privilege: nil, mode: .mp3First)
        XCTAssertEqual(allNetFail, .failure(kind: .network, detail: nil))

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 500, "data": []], status: 500)
        }
        let http500 = await resolver.resolve(songId: 9, privilege: nil, mode: .mp3First)
        XCTAssertEqual(http500, .failure(kind: .network, detail: nil))

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 404, "data": []])
        }
        let code404 = await resolver.resolve(songId: 9, privilege: nil, mode: .losslessFirst)
        XCTAssertEqual(code404, .failure(kind: .qualityUnavailable, detail: "code=404"))

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["data": []])
        }
        let codeMissing = await resolver.resolve(songId: 9, privilege: nil, mode: .losslessFirst)
        XCTAssertEqual(codeMissing, .failure(kind: .qualityUnavailable, detail: "code=-1"))
    }

    func testNullURLOnItemSkipsWithoutMarkingTrial() async {
        MockURLProtocol.reset()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust_resolver_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        let client = NcmAPIClient(session: makeSession(), storageDirectory: temp)
        let resolver = DownloadUrlResolver(client: client)

        MockURLProtocol.setHandler { _, _ in
            resolverJSONReply(["code": 200, "data": [makeResolverItem(url: nil)]])
        }
        let result = await resolver.resolve(songId: 77, privilege: SongPrivilege(st: -200, fee: 1), mode: .losslessFirst)
        XCTAssertEqual(result, .failure(kind: .qualityUnavailable, detail: "code=200"))
    }
}
