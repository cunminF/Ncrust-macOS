import Foundation
import NcrustCore
import NcrustNetwork
import XCTest
@testable import NcrustOffline

private struct AudioFixtureBundle {
    let flacA: Data
    let flacB: Data
    let mp3: Data
    let trial3: Data
}

private final class AudioFixtureStore: @unchecked Sendable {
    static let shared = AudioFixtureStore()
    private let lock = NSLock()
    private var cached: AudioFixtureBundle?

    func load() throws -> AudioFixtureBundle {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("ncrust_audio_fixtures_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let flacAURL = dir.appendingPathComponent("test12s.flac")
        let flacBURL = dir.appendingPathComponent("test12s_b.flac")
        let mp3URL = dir.appendingPathComponent("test12s.mp3")
        let trialURL = dir.appendingPathComponent("trial3s.flac")

        try runFFmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=12", "-c:a", "flac", "-y", flacAURL.path])
        try runFFmpeg(["-f", "lavfi", "-i", "sine=frequency=880:duration=12", "-c:a", "flac", "-y", flacBURL.path])
        try runFFmpeg(["-f", "lavfi", "-i", "sine=frequency=660:duration=12", "-c:a", "libmp3lame", "-q:a", "2", "-y", mp3URL.path])
        try runFFmpeg(["-f", "lavfi", "-i", "sine=frequency=440:duration=3", "-c:a", "flac", "-y", trialURL.path])

        let bundle = AudioFixtureBundle(
            flacA: try Data(contentsOf: flacAURL),
            flacB: try Data(contentsOf: flacBURL),
            mp3: try Data(contentsOf: mp3URL),
            trial3: try Data(contentsOf: trialURL)
        )
        XCTAssertFalse(bundle.flacA.isEmpty)
        XCTAssertFalse(bundle.mp3.isEmpty)
        cached = bundle
        return bundle
    }

    private func runFFmpeg(_ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "AudioFixture", code: Int(process.terminationStatus))
        }
    }
}

private final class ClockBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(_ value: Int64) { self.value = value }

    func get() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ delta: Int64) {
        lock.lock()
        value += delta
        lock.unlock()
    }
}

private final class RangeObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var records: [(rangeStart: Int64, partSizeOnDisk: Int64)] = []

    func append(rangeStart: Int64, partSizeOnDisk: Int64) {
        lock.lock()
        records.append((rangeStart, partSizeOnDisk))
        lock.unlock()
    }
}

private func dlEapiItem(
    url: String? = "https://cdn.test/song.flac",
    code: Int = 200,
    level: String = "lossless",
    type: String = "flac",
    br: Int64 = 900_000,
    size: Int64,
    freeTrial: Bool = false
) -> [String: Any] {
    var item: [String: Any] = [
        "id": 1,
        "code": code,
        "level": level,
        "type": type,
        "br": br,
        "size": size
    ]
    item["url"] = url ?? NSNull()
    if freeTrial {
        item["freeTrialInfo"] = ["start": 0, "end": 45]
    }
    return item
}

private func dlEapiReply(_ items: [[String: Any]]? = nil, code: Int = 200, status: Int = 200) -> MockReply {
    let root: [String: Any] = ["code": code, "data": items ?? []]
    let data = (try? JSONSerialization.data(withJSONObject: root)) ?? Data("{}".utf8)
    return MockReply(statusCode: status, headers: ["Content-Type": "application/json"], chunks: [data])
}

private func dlFullAudioReply(_ data: Data) -> MockReply {
    MockReply(statusCode: 200, headers: ["Content-Length": "\(data.count)"], chunks: [data])
}

private func dlSlowRangeReply(_ req: RecordedRequest, data: Data, chunkSize: Int, delay: TimeInterval) -> MockReply {
    if let range = req.rangeHeader, range.hasPrefix("bytes="),
       let startStr = range.dropFirst("bytes=".count).split(separator: "-").first,
       let start = Int64(startStr), start >= 0, start < Int64(data.count) {
        let tail = data.subdata(in: Int(start)..<data.count)
        return MockReply(
            statusCode: 206,
            headers: [
                "Content-Length": "\(tail.count)",
                "Content-Range": "bytes \(start)-\(data.count - 1)/\(data.count)"
            ],
            chunks: stride(from: 0, to: tail.count, by: chunkSize).map { dlChunk(tail, from: $0, count: chunkSize) },
            chunkDelay: delay
        )
    }
    return MockReply(
        statusCode: 200,
        headers: ["Content-Length": "\(data.count)"],
        chunks: stride(from: 0, to: data.count, by: chunkSize).map { dlChunk(data, from: $0, count: chunkSize) },
        chunkDelay: delay
    )
}

private func dlMakeSong(
    id: Int64,
    title: String = "歌名",
    artist: String = "歌手",
    cover: String? = "https://img.test/cover.jpg",
    durationMs: Int64 = 12_000
) -> Song {
    Song(
        id: id,
        name: title,
        artists: [ArtistItem(name: artist)],
        album: AlbumItem(id: nil, name: "专辑", picUrl: cover),
        durationMs: durationMs,
        privilege: SongPrivilege(st: 0, pl: 999_000, fee: 0)
    )
}

private func dlChunk(_ data: Data, from offset: Int, count: Int) -> Data {
    let end = min(data.count, offset + count)
    guard offset < end else { return Data() }
    return data.subdata(in: offset..<end)
}

private struct ManagerEnv {
    let root: URL
    let musicDir: URL
    let stagingDir: URL
    let metaDir: URL
    let session: URLSession
    let client: NcmAPIClient
    let manager: DownloadManager
}

final class DownloadManagerTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    @MainActor
    private func makeEnv(
        musicDirectoryOverride: URL? = nil
    ) async throws -> ManagerEnv {
        MockURLProtocol.reset()
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ncrust_dl_test_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let musicDir = root.appendingPathComponent("Music", isDirectory: true)
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        let metaDir = root.appendingPathComponent("meta", isDirectory: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)

        let client = NcmAPIClient(session: session, storageDirectory: root.appendingPathComponent("api", isDirectory: true))
        await client.updateCookieForExplicitLogin("MUSIC_U=fake; __csrf=x")

        let manager = DownloadManager(
            client: client,
            baseDirectory: musicDir,
            stagingDirectory: stagingDir,
            metadataDirectory: metaDir,
            musicDirectoryOverride: musicDirectoryOverride,
            session: session
        )
        manager.retryDelayScale = 0.01
        return ManagerEnv(
            root: root,
            musicDir: musicDir,
            stagingDir: stagingDir,
            metaDir: metaDir,
            session: session,
            client: client,
            manager: manager
        )
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 10, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
            await Task.yield()
        }
        return condition()
    }

    private func partURL(_ env: ManagerEnv, songId: Int64, ext: String = "flac") -> URL {
        env.stagingDir.appendingPathComponent("\(songId)_\(ext).part")
    }

    // MARK: - a) Normal download

    @MainActor
    func testNormalDownloadSucceedsWithCoverAndLocalLookup() async throws {
        let fixtures = try AudioFixtureStore.shared.load()
        let flac = fixtures.flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }
        let coverBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 0xFF, 0xD9])

        MockURLProtocol.setHandler { req, _ in
            switch req.routeKey {
            case "eapi":
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/1001.flac", size: Int64(flac.count))])
            case "cdn":
                return dlFullAudioReply(flac)
            default:
                return MockReply(statusCode: 200, headers: ["Content-Type": "image/jpeg"], chunks: [coverBytes])
            }
        }

        let song = dlMakeSong(id: 1001, title: "歌名", artist: "歌手", cover: "https://img.test/cover.jpg", durationMs: 12_000)
        XCTAssertTrue(env.manager.enqueue(song: song))
        XCTAssertFalse(env.manager.enqueue(song: song), "Duplicate active enqueue should be deduped")

        let ok = await waitUntil { env.manager.completed.contains { $0.id == 1001 } }
        XCTAssertTrue(ok, "Download timed out: tasks=\(env.manager.tasks)")

        XCTAssertTrue(env.manager.tasks.isEmpty, "Completed task should be removed from tasks like Android")
        let entry = try XCTUnwrap(env.manager.completed.first)
        XCTAssertEqual(entry.fileName, "歌手 - 歌名.flac")
        XCTAssertEqual(entry.ext, "flac")
        XCTAssertEqual(entry.level, "lossless")
        XCTAssertEqual(entry.br, 900_000)
        XCTAssertEqual(entry.sizeBytes, Int64(flac.count))
        XCTAssertTrue(entry.uri.hasPrefix("file://"))
        XCTAssertEqual(entry.tree, env.musicDir.path)

        let expectedFile = env.musicDir.appendingPathComponent("歌手 - 歌名.flac")
        XCTAssertEqual(entry.localFileURL?.path, expectedFile.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedFile.path))
        let diskData = try Data(contentsOf: expectedFile)
        XCTAssertEqual(diskData, flac)

        XCTAssertEqual(env.manager.localFileURL(for: 1001)?.path, expectedFile.path)
        XCTAssertTrue(env.manager.isDownloaded(songId: 1001))
        XCTAssertFalse(env.manager.isDownloading(songId: 1001))

        let coverURL = try XCTUnwrap(env.manager.localCoverURL(for: 1001))
        XCTAssertTrue(coverURL.isFileURL)
        XCTAssertEqual(coverURL.lastPathComponent, "1001.jpg")
        XCTAssertEqual(try Data(contentsOf: coverURL), coverBytes)
        XCTAssertEqual(entry.localCoverUri, coverURL.absoluteString)
        XCTAssertEqual(entry.toSong().album?.picUrl, coverURL.absoluteString)
        XCTAssertTrue(MockURLProtocol.coverRequests.first?.url?.absoluteString.contains("param=640y640") == true)

        let detachedURL = await Task.detached { env.manager.localFileURL(for: 1001) }.value
        XCTAssertEqual(detachedURL?.path, expectedFile.path)

        let provider: @Sendable (Int64) async -> URL? = { songId in env.manager.localFileURL(for: songId) }
        await env.client.setLocalPlaybackProvider(provider)
        let viaProvider = await provider(1001)
        XCTAssertEqual(viaProvider?.path, expectedFile.path)

        let indexData = try Data(contentsOf: env.metaDir.appendingPathComponent("offline_downloads.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: indexData) as? [String: Any])
        XCTAssertNotNil(json["1001"])
    }

    // MARK: - b) Resume after mid-stream network loss

    @MainActor
    func testResumeAfterConnectionLostUsesRangeAndAppends() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        let partFile = partURL(env, songId: 1002)
        let observation = RangeObservationBox()
        let cut = Int(Double(flac.count) * 0.4)
        let partialData = flac.subdata(in: 0..<cut)
        let subChunkSize = max(1, partialData.count / 4)

        MockURLProtocol.setHandler { req, index in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/1002.flac", size: Int64(flac.count))])
            }
            if req.routeKey == "cdn" {
                if index == 0 {
                    return MockReply(
                        statusCode: 200,
                        headers: ["Content-Length": "\(flac.count)"],
                        chunks: stride(from: 0, to: partialData.count, by: subChunkSize).map { offset in
                            dlChunk(partialData, from: offset, count: subChunkSize)
                        },
                        failError: URLError(.networkConnectionLost),
                        delayBeforeFail: 0.25
                    )
                }
                let rangeHeader = req.rangeHeader ?? ""
                XCTAssertTrue(rangeHeader.hasPrefix("bytes="), "Expected Range header on retry, got \(rangeHeader)")
                let startStr = rangeHeader.dropFirst("bytes=".count).split(separator: "-").first.map(String.init) ?? ""
                let start = Int64(startStr) ?? -1
                var onDiskSize: Int64 = 0
                if let attrs = try? FileManager.default.attributesOfItem(atPath: partFile.path),
                   let n = attrs[.size] as? NSNumber {
                    onDiskSize = n.int64Value
                }
                observation.append(rangeStart: start, partSizeOnDisk: onDiskSize)
                guard start >= 0, start < Int64(flac.count) else {
                    return MockReply(statusCode: 416, chunks: [Data()])
                }
                let tail = flac.subdata(in: Int(start)..<flac.count)
                return MockReply(
                    statusCode: 206,
                    headers: [
                        "Content-Length": "\(tail.count)",
                        "Content-Range": "bytes \(start)-\(flac.count - 1)/\(flac.count)"
                    ],
                    chunks: [tail]
                )
            }
            return MockReply(statusCode: 404, chunks: [Data()])
        }

        env.manager.enqueue(song: dlMakeSong(id: 1002))
        let ok = await waitUntil { env.manager.completed.contains { $0.id == 1002 } }
        XCTAssertTrue(ok, "Resume timed out: tasks=\(env.manager.tasks)")

        XCTAssertGreaterThanOrEqual(MockURLProtocol.cdnRequests.count, 2)
        let records = observation.records
        XCTAssertFalse(records.isEmpty)
        let firstRecord = try XCTUnwrap(records.first)
        XCTAssertGreaterThan(firstRecord.rangeStart, 0)
        XCTAssertEqual(firstRecord.rangeStart, firstRecord.partSizeOnDisk, "Range start must equal existing .part byte count")
        XCTAssertLessThan(firstRecord.rangeStart, Int64(flac.count))
        XCTAssertEqual(MockURLProtocol.cdnRequests[1].rangeHeader, "bytes=\(firstRecord.rangeStart)-")

        let diskData = try Data(contentsOf: env.musicDir.appendingPathComponent("歌手 - 歌名.flac"))
        XCTAssertEqual(diskData.count, flac.count)
        XCTAssertEqual(diskData, flac)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partFile.path), "Staging .part should be deleted after commit")
    }

    // MARK: - c) Range ignored -> 200 overwrite from scratch

    @MainActor
    func testRangeIgnored200OverwritesFromScratch() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: env.stagingDir, withIntermediateDirectories: true)
        let part = partURL(env, songId: 1003)
        let preexisting = flac.subdata(in: 0..<10_000)
        try preexisting.write(to: part)

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/1003.flac", size: Int64(flac.count))])
            }
            if req.routeKey == "cdn" {
                return dlFullAudioReply(flac)
            }
            return MockReply(statusCode: 404, chunks: [Data()])
        }

        env.manager.enqueue(song: dlMakeSong(id: 1003))
        let ok = await waitUntil { env.manager.completed.contains { $0.id == 1003 } }
        XCTAssertTrue(ok, "Download timed out: \(env.manager.tasks)")

        XCTAssertEqual(MockURLProtocol.cdnRequests.first?.rangeHeader, "bytes=10000-")
        let diskData = try Data(contentsOf: env.musicDir.appendingPathComponent("歌手 - 歌名.flac"))
        XCTAssertEqual(diskData.count, flac.count)
        XCTAssertEqual(diskData, flac)
    }

    @MainActor
    func testAlreadyCompletePartSkipsHTTPAndCommits() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: env.stagingDir, withIntermediateDirectories: true)
        try flac.write(to: partURL(env, songId: 1010))

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/1010.flac", size: Int64(flac.count))])
            }
            return MockReply(statusCode: 500, chunks: [Data()])
        }

        env.manager.enqueue(song: dlMakeSong(id: 1010))
        let ok = await waitUntil { env.manager.completed.contains { $0.id == 1010 } }
        XCTAssertTrue(ok)
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, 0, "Complete .part of expected size should skip HTTP per Android rule")
    }

    // MARK: - d) NCM / m4a rejection

    @MainActor
    func testRejectsNcmHeaderAndM4aContainer() async throws {
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        var ncmBytes = Data([0x43, 0x54, 0x45, 0x4E, 0x46, 0x44, 0x41, 0x4D])
        ncmBytes.append(Data(repeating: 0xAB, count: 64))

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/ncm.flac", size: Int64(ncmBytes.count))])
            }
            return dlFullAudioReply(ncmBytes)
        }

        env.manager.enqueue(song: dlMakeSong(id: 1004))
        let failedNcm = await waitUntil {
            env.manager.tasks.first { $0.id == 1004 }?.status == .failed
        }
        XCTAssertTrue(failedNcm)
        let ncmTask = try XCTUnwrap(env.manager.tasks.first { $0.id == 1004 })
        XCTAssertEqual(ncmTask.errorKind, .ncmForbidden)
        XCTAssertEqual(ncmTask.errorKind?.rawValue, "NCM_FORBIDDEN")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL(env, songId: 1004).path))
        XCTAssertTrue(env.manager.completed.isEmpty)

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/m4a.m4a", type: "m4a", size: 1234)])
            }
            return dlFullAudioReply(Data())
        }
        let cdnBefore = MockURLProtocol.cdnRequests.count
        env.manager.enqueue(song: dlMakeSong(id: 1005))
        let failedM4a = await waitUntil {
            env.manager.tasks.first { $0.id == 1005 }?.status == .failed
        }
        XCTAssertTrue(failedM4a)
        let m4aTask = try XCTUnwrap(env.manager.tasks.first { $0.id == 1005 })
        XCTAssertEqual(m4aTask.errorKind, .containerUnsupported)
        XCTAssertEqual(m4aTask.errorKind?.rawValue, "CONTAINER_UNSUPPORTED")
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, cdnBefore, "m4a should be rejected in resolver without CDN download")
        XCTAssertTrue(env.manager.completed.isEmpty)
    }

    // MARK: - e) Trial rejection and duration checks

    @MainActor
    func testRejectsTrialURLAndShortDurationAndTrialRatio() async throws {
        let fixtures = try AudioFixtureStore.shared.load()
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/trial45.flac", size: 99_999, freeTrial: true)])
            }
            return dlFullAudioReply(fixtures.flacA)
        }
        let cdnBefore = MockURLProtocol.cdnRequests.count
        env.manager.enqueue(song: dlMakeSong(id: 1006))
        let trialFailed = await waitUntil {
            env.manager.tasks.first { $0.id == 1006 }?.status == .failed
        }
        XCTAssertTrue(trialFailed)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 1006 }?.errorKind, .trialOnly)
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, cdnBefore, "freeTrialInfo must not trigger CDN download")

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/short3.flac", size: Int64(fixtures.trial3.count))])
            }
            return dlFullAudioReply(fixtures.trial3)
        }
        env.manager.enqueue(song: dlMakeSong(id: 1007, title: "short"))
        let shortFailed = await waitUntil {
            env.manager.tasks.first { $0.id == 1007 }?.status == .failed
        }
        XCTAssertTrue(shortFailed)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 1007 }?.errorKind, .incomplete)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL(env, songId: 1007).path))

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/ratio.flac", size: Int64(fixtures.flacA.count))])
            }
            return dlFullAudioReply(fixtures.flacA)
        }
        env.manager.enqueue(song: dlMakeSong(id: 1008, title: "ratio", durationMs: 180_000))
        let ratioFailed = await waitUntil {
            env.manager.tasks.first { $0.id == 1008 }?.status == .failed
        }
        XCTAssertTrue(ratioFailed)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 1008 }?.errorKind, .trialOnly)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL(env, songId: 1008).path))
        XCTAssertTrue(env.manager.completed.isEmpty)
    }

    // MARK: - f) Size mismatch

    @MainActor
    func testByteCountMismatchIsIncomplete() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/badsize.flac", size: Int64(flac.count) + 100)])
            }
            return dlFullAudioReply(flac)
        }

        env.manager.enqueue(song: dlMakeSong(id: 1009))
        let failed = await waitUntil {
            env.manager.tasks.first { $0.id == 1009 }?.status == .failed
        }
        XCTAssertTrue(failed)
        let task = try XCTUnwrap(env.manager.tasks.first { $0.id == 1009 })
        XCTAssertEqual(task.errorKind, .incomplete)
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, 1, "INCOMPLETE must not be retried as NETWORK")
        XCTAssertTrue(env.manager.completed.isEmpty)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: env.musicDir.path)) ?? []
        XCTAssertTrue(files.isEmpty)
    }

    // MARK: - g) Local priority, cooldown, delete, persistence

    @MainActor
    func testLocalPriorityCooldownDeleteAndPersistenceRecovery() async throws {
        let fixtures = try AudioFixtureStore.shared.load()
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, index in
            switch req.routeKey {
            case "eapi":
                let url = index == 0 ? "https://cdn.test/a.flac" : "https://cdn.test/b.flac"
                let size = index == 0 ? fixtures.flacA.count : fixtures.flacB.count
                return dlEapiReply([dlEapiItem(url: url, size: Int64(size))])
            case "cdn":
                return dlFullAudioReply(req.url?.path == "/a.flac" ? fixtures.flacA : fixtures.flacB)
            default:
                return MockReply(statusCode: 200, chunks: [Data([1, 2, 3, 4])])
            }
        }

        let sA = dlMakeSong(id: 7001, title: "SongA", artist: "ArtistA")
        let sB = dlMakeSong(id: 7002, title: "SongB", artist: "ArtistB")
        XCTAssertEqual(env.manager.enqueue(songs: [sA, sB]), 2)

        let ok = await waitUntil { env.manager.completed.count == 2 && env.manager.tasks.isEmpty }
        XCTAssertTrue(ok, "Two serial downloads timed out: tasks=\(env.manager.tasks) completed=\(env.manager.completed.count)")
        XCTAssertEqual(env.manager.completed.count, 2)

        let nonCoverRoutes = Array(MockURLProtocol.requests.map(\.routeKey).filter { $0 != "cover" }.prefix(4))
        XCTAssertEqual(nonCoverRoutes, ["eapi", "cdn", "eapi", "cdn"], "Serial worker must download one song at a time in order")

        XCTAssertNotNil(env.manager.localFileURL(for: 7001))
        XCTAssertNotNil(env.manager.localFileURL(for: 7002))

        let clock = ClockBox(Int64(Date().timeIntervalSince1970 * 1000))
        env.manager.box.nowMs = { clock.get() }
        env.manager.markLocalPlaybackError(songId: 7001)
        XCTAssertNil(env.manager.localFileURL(for: 7001), "Cooling-down song must not be served locally")
        XCTAssertNotNil(env.manager.localFileURL(for: 7002), "Cooldown must be per-song")

        clock.advance(59_000)
        XCTAssertNil(env.manager.localFileURL(for: 7001))
        clock.advance(2_000)
        XCTAssertNotNil(env.manager.localFileURL(for: 7001), "Cooldown should expire after LOCAL_ERROR_COOLDOWN_MS (60s)")

        let customDir = env.root.appendingPathComponent("CustomMusic", isDirectory: true)
        env.manager.setQualityMode(.losslessOnly)
        env.manager.setDirectoryURL(customDir)
        env.manager.setWifiOnly(true)
        XCTAssertEqual(env.manager.settings.directoryPath, customDir.path)
        XCTAssertEqual(env.manager.settings.qualityMode, .losslessOnly)
        XCTAssertTrue(env.manager.settings.wifiOnly)

        let manager2 = DownloadManager(
            client: env.client,
            baseDirectory: env.musicDir,
            stagingDirectory: env.stagingDir,
            metadataDirectory: env.metaDir,
            session: env.session
        )
        defer { manager2.stopAllForAppTermination() }

        XCTAssertEqual(manager2.completed.count, 2, "Re-init must restore completed index from disk")
        XCTAssertEqual(manager2.settings.qualityMode, .losslessOnly)
        XCTAssertEqual(manager2.settings.directoryPath, customDir.path)
        XCTAssertTrue(manager2.settings.wifiOnly)
        XCTAssertNotNil(manager2.localFileURL(for: 7001))
        XCTAssertNotNil(manager2.localCoverURL(for: 7002))

        let fileA = try XCTUnwrap(manager2.completed.first { $0.song.id == 7001 }?.localFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileA.path))
        manager2.deleteDownloaded(songId: 7001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.metaDir.appendingPathComponent("covers/7001.jpg").path))
        XCTAssertEqual(manager2.completed.map(\.song.id), [7002])
        XCTAssertNil(manager2.localFileURL(for: 7001))
        XCTAssertNil(manager2.localCoverURL(for: 7001))
        XCTAssertFalse(manager2.isDownloaded(songId: 7001))

        let manager3 = DownloadManager(
            client: env.client,
            baseDirectory: env.musicDir,
            stagingDirectory: env.stagingDir,
            metadataDirectory: env.metaDir,
            session: env.session
        )
        defer { manager3.stopAllForAppTermination() }
        XCTAssertEqual(manager3.completed.map(\.song.id), [7002])
        XCTAssertNil(manager3.localFileURL(for: 7001))
    }

    // MARK: - Filename collision, overwrite, directory precedence, MP3 fallback

    @MainActor
    func testSameNameConflictSameSongOverwriteAndDirectoryPrecedence() async throws {
        let fixtures = try AudioFixtureStore.shared.load()
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, index in
            switch req.routeKey {
            case "eapi":
                return index == 0
                    ? dlEapiReply([dlEapiItem(url: "https://cdn.test/5001.flac", size: Int64(fixtures.flacA.count))])
                    : dlEapiReply([dlEapiItem(url: "https://cdn.test/5002.flac", size: Int64(fixtures.flacB.count))])
            case "cdn":
                return dlFullAudioReply(req.url?.path == "/5001.flac" ? fixtures.flacA : fixtures.flacB)
            default:
                return MockReply(statusCode: 500, chunks: [Data()])
            }
        }

        let s1 = dlMakeSong(id: 5001, title: "Same", artist: "Artist", cover: nil)
        let s2 = dlMakeSong(id: 5002, title: "Same", artist: "Artist", cover: nil)
        env.manager.enqueue(songs: [s1, s2])
        let ok = await waitUntil { env.manager.completed.count == 2 }
        XCTAssertTrue(ok)

        let firstURL = env.musicDir.appendingPathComponent("Artist - Same.flac")
        let secondURL = env.musicDir.appendingPathComponent("Artist - Same_5002.flac")
        XCTAssertEqual(try Data(contentsOf: firstURL), fixtures.flacA)
        XCTAssertEqual(try Data(contentsOf: secondURL), fixtures.flacB)

        // Same song re-download overwrites in place without creating a suffixed copy.
        MockURLProtocol.setHandler { req, _ in
            switch req.routeKey {
            case "eapi":
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/5001.flac", size: Int64(fixtures.flacA.count))])
            case "cdn":
                return dlFullAudioReply(fixtures.flacA)
            default:
                return MockReply(statusCode: 500, chunks: [Data()])
            }
        }
        env.manager.enqueue(song: s1)
        let reloaded = await waitUntil { taskCountIsZero(env.manager) }
        XCTAssertTrue(reloaded)
        XCTAssertEqual(env.manager.completed.count, 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: env.musicDir.path).sorted()
        XCTAssertEqual(files, ["Artist - Same.flac", "Artist - Same_5002.flac"])

        // setDirectoryURL updates settings and next download goes there.
        let customDir = env.root.appendingPathComponent("NewTarget", isDirectory: true)
        env.manager.setDirectoryURL(customDir)
        env.manager.enqueue(song: dlMakeSong(id: 5003, title: "Other", artist: "B", cover: nil))
        let thirdOK = await waitUntil { env.manager.completed.contains { $0.song.id == 5003 } }
        XCTAssertTrue(thirdOK)
        let entry3 = try XCTUnwrap(env.manager.completed.first { $0.song.id == 5003 })
        XCTAssertEqual(entry3.tree, customDir.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: customDir.appendingPathComponent("B - Other.flac").path))

        // musicDirectoryOverride used when directoryPath is nil.
        let overrideDir = env.root.appendingPathComponent("OverrideDir", isDirectory: true)
        let overrideEnv = try await makeEnv(musicDirectoryOverride: overrideDir)
        defer {
            overrideEnv.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: overrideEnv.root)
        }
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/ov.flac", size: Int64(fixtures.flacA.count))])
            }
            return dlFullAudioReply(fixtures.flacA)
        }
        overrideEnv.manager.enqueue(song: dlMakeSong(id: 5004, cover: nil))
        let overrideOK = await waitUntil { overrideEnv.manager.completed.contains { $0.song.id == 5004 } }
        XCTAssertTrue(overrideOK)
        XCTAssertTrue(FileManager.default.fileExists(atPath: overrideDir.appendingPathComponent("歌手 - 歌名.flac").path))
    }

    @MainActor
    private func taskCountIsZero(_ manager: DownloadManager) -> Bool {
        manager.tasks.isEmpty
    }

    @MainActor
    func testMp3FallbackInLosslessFirstAndLosslessOnlyRejectsMp3() async throws {
        let fixtures = try AudioFixtureStore.shared.load()
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, index in
            if req.routeKey == "eapi" {
                if index == 0 {
                    return dlEapiReply(nil, code: 404)
                }
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/song.mp3", level: "exhigh", type: "mp3", br: 320_000, size: Int64(fixtures.mp3.count))])
            }
            return dlFullAudioReply(fixtures.mp3)
        }

        env.manager.enqueue(song: dlMakeSong(id: 6001, cover: nil))
        let ok = await waitUntil { env.manager.completed.contains { $0.song.id == 6001 } }
        XCTAssertTrue(ok, "MP3 fallback timed out: \(env.manager.tasks)")
        let entry = try XCTUnwrap(env.manager.completed.first { $0.song.id == 6001 })
        XCTAssertEqual(entry.ext, "mp3")
        XCTAssertEqual(entry.level, "exhigh")
        XCTAssertEqual(entry.fileName, "歌手 - 歌名.mp3")
        XCTAssertEqual(try Data(contentsOf: env.musicDir.appendingPathComponent("歌手 - 歌名.mp3")), fixtures.mp3)

        env.manager.setQualityMode(.losslessOnly)
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/only.mp3", level: "lossless", type: "mp3", size: Int64(fixtures.mp3.count))])
            }
            return dlFullAudioReply(fixtures.mp3)
        }
        let cdnBefore = MockURLProtocol.cdnRequests.count
        env.manager.enqueue(song: dlMakeSong(id: 6002, cover: nil))
        let failed = await waitUntil { env.manager.tasks.first { $0.id == 6002 }?.status == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 6002 }?.errorKind, .qualityUnavailable)
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, cdnBefore)
    }

    // MARK: - Pause / resume / cancel / retry / termination

    @MainActor
    func testPauseResumeCancelAndTerminationKeepOrCleanPartsWithoutFalseFailure() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/slow.flac", size: Int64(flac.count))])
            }
            return dlSlowRangeReply(req, data: flac, chunkSize: 16_384, delay: 0.06)
        }

        // Pause running download preserves .part and sets .paused.
        env.manager.enqueue(song: dlMakeSong(id: 8001, cover: nil))
        let running = await waitUntil {
            let t = env.manager.tasks.first { $0.id == 8001 }
            return t?.status == .running && (t?.downloadedBytes ?? 0) > 0
        }
        XCTAssertTrue(running, "Slow download did not report running progress in time")
        env.manager.pause(taskId: 8001)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 8001 }?.status, .paused)
        XCTAssertFalse(env.manager.isDownloading(songId: 8001))

        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 8001 }?.status, .paused)
        XCTAssertFalse(env.manager.completed.contains { $0.song.id == 8001 })

        // Resume completes from preserved .part.
        env.manager.resume(taskId: 8001)
        let resumed = await waitUntil { env.manager.completed.contains { $0.song.id == 8001 } }
        XCTAssertTrue(resumed, "Resume timed out: \(env.manager.tasks)")
        XCTAssertEqual(try Data(contentsOf: env.musicDir.appendingPathComponent("歌手 - 歌名.flac")), flac)

        // Cancel removes from tasks and never commits.
        env.manager.enqueue(song: dlMakeSong(id: 8002, title: "B", cover: nil))
        let running2 = await waitUntil { env.manager.tasks.first { $0.id == 8002 }?.status == .running }
        XCTAssertTrue(running2)
        env.manager.cancel(taskId: 8002)
        XCTAssertFalse(env.manager.tasks.contains { $0.id == 8002 })
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(env.manager.completed.contains { $0.song.id == 8002 })

        // stopAllForAppTermination cancels active child without marking failed.
        env.manager.enqueue(song: dlMakeSong(id: 8003, title: "C", cover: nil))
        let running3 = await waitUntil { env.manager.tasks.first { $0.id == 8003 }?.status == .running }
        XCTAssertTrue(running3)
        env.manager.stopAllForAppTermination()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let stoppedTask = try XCTUnwrap(env.manager.tasks.first { $0.id == 8003 })
        XCTAssertEqual(stoppedTask.status, .paused)
        XCTAssertNil(stoppedTask.errorKind)
        XCTAssertFalse(env.manager.completed.contains { $0.song.id == 8003 })
    }

    @MainActor
    func testPauseAllResumeAllRetryAndRetryAllFailed() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        // All fail fast with QUALITY_UNAVAILABLE (non-network, no retries).
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply(nil, code: 404)
            }
            return dlFullAudioReply(flac)
        }

        let songs = [dlMakeSong(id: 9001, title: "1", cover: nil), dlMakeSong(id: 9002, title: "2", cover: nil)]
        env.manager.enqueue(songs: songs)
        let allFailed = await waitUntil { env.manager.tasks.filter { $0.status == .failed }.count == 2 }
        XCTAssertTrue(allFailed)

        // Switch mock to success; retry single failed task.
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/ok.flac", size: Int64(flac.count))])
            }
            return dlFullAudioReply(flac)
        }
        env.manager.retry(taskId: 9001)
        let oneOK = await waitUntil { env.manager.completed.contains { $0.song.id == 9001 } }
        XCTAssertTrue(oneOK)
        XCTAssertEqual(env.manager.tasks.count, 1)
        XCTAssertEqual(env.manager.tasks.first?.id, 9002)

        // Retry remaining via retryAllFailed.
        env.manager.retryAllFailed()
        let restOK = await waitUntil { env.manager.completed.count == 2 && env.manager.tasks.isEmpty }
        XCTAssertTrue(restOK)

        // pauseAll / resumeAll on queued+running slow tasks.
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/slow2.flac", size: Int64(flac.count))])
            }
            return dlSlowRangeReply(req, data: flac, chunkSize: 16_384, delay: 0.08)
        }
        let more = (9003...9005).map { dlMakeSong(id: Int64($0), title: "\($0)", cover: nil) }
        env.manager.enqueue(songs: more)
        let anyRunning = await waitUntil { env.manager.tasks.contains { $0.status == .running } }
        XCTAssertTrue(anyRunning)
        env.manager.pauseAll()
        XCTAssertTrue(env.manager.tasks.allSatisfy { $0.status == .paused })

        env.manager.resumeAll()
        let resumedAll = await waitUntil { env.manager.completed.filter { (9003...9005).contains($0.song.id) }.count == 3 }
        XCTAssertTrue(resumedAll, "resumeAll timed out: \(env.manager.tasks)")
    }

    @MainActor
    func testNetworkRetriesExhaustedAfterInitialPlusThreeRetries() async throws {
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        // CDN always fails networkConnectionLost; verify attempt budget = 1 initial + 3 retries = 4 HTTP tries.
        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/fail.flac", size: 192_765)])
            }
            return MockReply(
                statusCode: 200,
                headers: ["Content-Length": "192765"],
                chunks: [Data([0x66, 0x4C, 0x61, 0x43])],
                failError: URLError(.networkConnectionLost),
                delayBeforeFail: 0.02
            )
        }

        env.manager.enqueue(song: dlMakeSong(id: 9501, cover: nil))
        let failed = await waitUntil(timeout: 10) {
            env.manager.tasks.first { $0.id == 9501 }?.status == .failed
        }
        XCTAssertTrue(failed)
        XCTAssertEqual(env.manager.tasks.first { $0.id == 9501 }?.errorKind, .network)
        XCTAssertEqual(MockURLProtocol.cdnRequests.count, 4, "Android allows attempt=0..3 retries (initial + 3 retries = 4 tries)")
    }

    @MainActor
    func testReadabilityCacheTTLExpiresAndRefreshes() async throws {
        let flac = try AudioFixtureStore.shared.load().flacA
        let env = try await makeEnv()
        defer {
            env.manager.stopAllForAppTermination()
            try? FileManager.default.removeItem(at: env.root)
        }

        MockURLProtocol.setHandler { req, _ in
            if req.routeKey == "eapi" {
                return dlEapiReply([dlEapiItem(url: "https://cdn.test/cache.flac", size: Int64(flac.count))])
            }
            return dlFullAudioReply(flac)
        }

        env.manager.enqueue(song: dlMakeSong(id: 9601, cover: nil))
        let ok = await waitUntil { env.manager.completed.contains { $0.song.id == 9601 } }
        XCTAssertTrue(ok)
        let fileURL = env.musicDir.appendingPathComponent("歌手 - 歌名.flac")
        let hiddenURL = env.root.appendingPathComponent("hidden.flac")

        let clock = ClockBox(Int64(Date().timeIntervalSince1970 * 1000))
        env.manager.box.nowMs = { clock.get() }

        // Prime readable=true cache.
        XCTAssertNotNil(env.manager.localFileURL(for: 9601))
        try FileManager.default.moveItem(at: fileURL, to: hiddenURL)
        clock.advance(1_000)
        XCTAssertNotNil(env.manager.localFileURL(for: 9601), "Within 20s READABILITY_CACHE_TTL cached true is reused")
        clock.advance(20_000)
        XCTAssertNil(env.manager.localFileURL(for: 9601), "After TTL expiry missing file is detected")

        try FileManager.default.moveItem(at: hiddenURL, to: fileURL)
        clock.advance(1_000)
        XCTAssertNil(env.manager.localFileURL(for: 9601), "Cached false readability is reused within TTL")
        clock.advance(20_000)
        XCTAssertNotNil(env.manager.localFileURL(for: 9601), "After TTL expiry restored file becomes readable again")
    }
}
