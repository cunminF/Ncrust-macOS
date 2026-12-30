import XCTest
import AppKit
import Foundation
@testable import NcrustApp
import NcrustCore
import NcrustNetwork
import MediaPlayer

final class PlayerEngineTests: XCTestCase {
    private var tempRoot: URL!
    private var client: NcmAPIClient!
    private var persistence: AppPersistence!

    override func setUp() {
        super.setUp()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ncrust-app-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        client = NcmAPIClient(storageDirectory: tempRoot.appendingPathComponent("store"))
        persistence = AppPersistence(directory: tempRoot.appendingPathComponent("persist"))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeSong(id: Int64, name: String) -> Song {
        Song(id: id, name: name, artists: [ArtistItem(id: 1, name: "测试歌手")], album: AlbumItem(id: 10, name: "测试专辑", picUrl: nil), durationMs: 12000)
    }

    @MainActor
    func testQueueDedupeInvariantsAndModeCycle() {
        let player = PlayerEngine(client: client, persistence: persistence)
        player.settingsProvider = { AppSettings() }
        let s1 = makeSong(id: 1, name: "A")
        let s2 = makeSong(id: 2, name: "B")
        let s1dup = makeSong(id: 1, name: "A-dup")
        let s3 = makeSong(id: 3, name: "C")

        var seen = Set<Int64>()
        let unique = [s1, s2, s1dup, s3].filter { $0.id > 0 && seen.insert($0.id).inserted }
        player.replaceQueue(uniqueSongs: unique, startIndex: 1, nextMode: .cycle, nextFmMode: false, sourceId: "", sourceTitle: "测试")
        XCTAssertEqual(player.queue.map(\.id), [1, 2, 3], "重复 ID 只保留第一次出现且保序")
        XCTAssertEqual(player.currentSong?.id, 2)
        player.insertNext(song: Song(id: 9, name: "插到下一首"))
        XCTAssertEqual(player.queue.map(\.id), [1, 2, 9, 3])
        XCTAssertEqual(player.currentSong?.id, 2, "插入下一首不改变当前曲")
        player.removeFromQueue(at: 0)
        XCTAssertEqual(player.currentSong?.id, 2, "删除当前曲之前的歌后，当前曲身份不变")

        player.setMode(.cycle)
        XCTAssertEqual(player.mode, .cycle)
        player.cycleUserMode()
        XCTAssertEqual(player.mode, .single)
        player.cycleUserMode()
        XCTAssertEqual(player.mode, .shuffle)
        player.cycleUserMode()
        XCTAssertEqual(player.mode, .line)
        player.cycleUserMode()
        XCTAssertEqual(player.mode, .cycle)
    }

    @MainActor
    private func makeFLAC(seconds: Int, freq: Int, name: String) throws -> URL {
        let url = tempRoot.appendingPathComponent("\(name).flac")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        proc.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "sine=frequency=\(freq):duration=\(seconds)",
            "-c:a", "flac", url.path
        ]
        let err = Pipe()
        proc.standardError = err
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let data = err.fileHandleForReading.readDataToEndOfFile()
            throw NSError(domain: "ffmpeg", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? ""])
        }
        return url
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 8, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    @MainActor
    func testLocalFLACPlaybackSeekPauseResumeAndOffsetPlay() async throws {
        _ = NSApplication.shared
        let flac1 = try makeFLAC(seconds: 12, freq: 440, name: "tone12")
        let flac2 = try makeFLAC(seconds: 15, freq: 660, name: "tone15")

        let localMap: [Int64: URL] = [101: flac1, 102: flac2]
        await client.setLocalPlaybackProvider { id in
            localMap[id]
        }

        let player = PlayerEngine(client: client, persistence: persistence)
        player.settingsProvider = { AppSettings(qualityIndex: 3, gaplessPlayback: false, trialPlaybackEnabled: true) }
        player.sessionValidProvider = { false }
        let s1 = makeSong(id: 101, name: "本地曲一")
        let s2 = Song(id: 102, name: "本地曲二", artists: [ArtistItem(name: "测试歌手")], durationMs: 15000)

        player.replaceQueueAndPlay(songs: [s1, s2], startIndex: 0, sourceTitle: "离线测试")
        let started = await waitUntil(timeout: 10) {
            player.isPlaying && player.positionMs > 150
        }
        XCTAssertTrue(started, "AVPlayer 应真实播放本地 FLAC 并推进进度（isPlaying=\(player.isPlaying), pos=\(player.positionMs)）")
        XCTAssertTrue(player.isLocalPlayback, "本地优先命中应标记 isLocalPlayback")
        XCTAssertEqual(player.qualityBadgeText, "本地·FLAC")
        let npInfo = MPNowPlayingInfoCenter.default().nowPlayingInfo
        XCTAssertEqual(npInfo?[MPMediaItemPropertyTitle] as? String, "本地曲一", "NowPlayingInfo 应同步当前曲目")

        XCTAssertGreaterThan(player.durationMs, 10_000, "本地 FLAC 时长应约为 12s，实际 \(player.durationMs)")

        // seek 到 5 秒
        player.seek(toSeconds: 5.0)
        let seeked = await waitUntil(timeout: 5) {
            abs(player.positionMs - 5000) < 700 && player.isPlaying
        }
        XCTAssertTrue(seeked, "seek 到 5s 后应在附近继续播放，实际 pos=\(player.positionMs)")

        // 暂停且位置保持稳定
        player.pause()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let pausedPos = player.positionMs
        XCTAssertFalse(player.isPlaying)
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertLessThan(abs(player.positionMs - pausedPos), 150, "暂停期间位置不应继续推进")

        // 识曲「从匹配位置播放」：第二首从 7s 起播
        player.playFromOffset(song: s2, startTimeMs: 7000)
        let offsetPlayed = await waitUntil(timeout: 10) {
            player.currentSong?.id == 102 && player.isPlaying && player.positionMs > 7300 && player.positionMs < 10000
        }
        XCTAssertTrue(offsetPlayed, "应从 ~7s 起播并向前推进，实际 song=\(player.currentSong?.id ?? -1) pos=\(player.positionMs)")

        player.pause()
        player.persistSessionIfNeeded(force: true)
    }

    private final class OfflineFailProtocol: URLProtocol {
        nonisolated(unsafe) static var requestCount = 0
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.requestCount += 1
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
        override func stopLoading() {}
    }

    @MainActor
    func testOfflinePlaybackWithNetworkCompletelyDownMakesZeroRequests() async throws {
        _ = NSApplication.shared
        OfflineFailProtocol.requestCount = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineFailProtocol.self]
        config.httpCookieStorage = nil
        let offlineSession = URLSession(configuration: config)

        let offlineClient = NcmAPIClient(session: offlineSession, storageDirectory: tempRoot.appendingPathComponent("offline-store"))
        let flac = try makeFLAC(seconds: 12, freq: 330, name: "offline-tone")
        await offlineClient.setLocalPlaybackProvider { id in id == 301 ? flac : nil }

        let offlinePersistence = AppPersistence(directory: tempRoot.appendingPathComponent("offline-persist"))
        let song = makeSong(id: 301, name: "断网本地曲")
        offlinePersistence.storeLyrics(songId: song.id, lines: [LrcLine(timeMs: 0, text: "缓存歌词")])
        OfflineFailProtocol.requestCount = 0

        let player = PlayerEngine(client: offlineClient, persistence: offlinePersistence)
        player.settingsProvider = { AppSettings(qualityIndex: 3, gaplessPlayback: false, trialPlaybackEnabled: true) }
        player.sessionValidProvider = { false }
        player.replaceQueueAndPlay(songs: [song], startIndex: 0, sourceTitle: "断网测试")

        let ok = await waitUntil(timeout: 8) { player.isPlaying && player.positionMs > 150 }
        XCTAssertTrue(ok, "完全断网时应能播放本地已下载 FLAC")
        XCTAssertTrue(player.isLocalPlayback)
        try? await Task.sleep(nanoseconds: 800_000_000)
        player.pause()
        XCTAssertEqual(OfflineFailProtocol.requestCount, 0, "断网本地优先播放期间不应发出任何网络请求，实际发出了 \(OfflineFailProtocol.requestCount) 次")
    }
}
