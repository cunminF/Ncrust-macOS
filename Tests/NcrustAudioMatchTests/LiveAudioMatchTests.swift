import XCTest
import Foundation
import AppKit
import NcrustCore
import NcrustNetwork
@testable import NcrustAudioMatch

@MainActor
final class LiveAudioMatchTests: XCTestCase {
    static var assetDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/NcrustApp/Resources/audio_match", isDirectory: true)
    }

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
    }

    private func floatArray(fromData data: Data) -> [Float] {
        let count = data.count / 4
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                if let dstBase = dst.baseAddress, let srcBase = src.baseAddress {
                    memcpy(dstBase, srcBase, count * 4)
                }
            }
        }
        return out
    }

    private func runFFmpeg(arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = arguments
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("ffmpeg-am-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: logURL.path, contents: Data())
        let handle = try FileHandle(forWritingTo: logURL)
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        while process.isRunning {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try? handle.close()
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: logURL)
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "LiveAudioMatchTest", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed: \(log.suffix(600))"])
        }
    }

    func testLiveRecognizeKnownSongSlice() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_AM_LIVE"] == "1" else {
            throw XCTSkip("设置 NCRUST_AM_LIVE=1 运行真实歌曲端到端识别测试")
        }

        let cookiePath = NSHomeDirectory() + "/.ncrust-macos-dev/cookie.txt"
        let rawCookie = try String(contentsOfFile: cookiePath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(rawCookie.isEmpty, "真实登录 Cookie 文件为空：\(cookiePath)")

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("ncrust-am-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let client = NcmAPIClient(storageDirectory: workDir.appendingPathComponent("ncm-storage"))
        await client.updateCookieForExplicitLogin(rawCookie)

        // 优先江南 108914；若无可播完整地址则循环搜索找一首非试听可播放曲目
        var chosenSongId: Int64 = 108914
        var chosenSongName = "江南"
        var chosenURL: URL? = nil
        var chosenLevel = ""

        let directResult = await client.fetchSongURL(songId: 108914, level: "exhigh")
        if !directResult.isTrial, let url = directResult.remoteURL {
            chosenURL = url
            chosenLevel = directResult.actualLevel ?? "exhigh"
        } else {
            print("LIVE_SOURCE 108914 不可完整播放 isTrial=\(directResult.isTrial)，尝试搜索替代曲目")
            let candidates: [Int64] = [108914, 185809, 185924, 108783, 108785, 327154]
            var tried = Set<Int64>([108914])
            let search = try? await client.search(keyword: "江南 林俊杰", type: 1, limit: 20)
            let searchedIds = (search?.songs ?? []).map(\.id)
            for sid in candidates + searchedIds where tried.insert(sid).inserted {
                let res = await client.fetchSongURL(songId: sid, level: "exhigh")
                if !res.isTrial, let url = res.remoteURL {
                    chosenSongId = sid
                    chosenURL = url
                    chosenLevel = res.actualLevel ?? "exhigh"
                    chosenSongName = search?.songs.first(where: { $0.id == sid })?.name ?? "song-\(sid)"
                    break
                }
            }
        }

        let remoteURL = try XCTUnwrap(chosenURL, "未找到可完整播放的非试听 URL")
        print("LIVE_SOURCE songId=\(chosenSongId) name=\(chosenSongName) level=\(chosenLevel) host=\(remoteURL.host ?? "")")

        // 下载完整歌曲文件到临时目录，避免 ffmpeg 直接拉流不稳定
        let (downloadTmp, downloadResp) = try await URLSession.shared.download(from: remoteURL)
        guard let http = downloadResp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "LiveAudioMatchTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "下载音频失败 HTTP \((downloadResp as? HTTPURLResponse)?.statusCode ?? -1)"])
        }
        let audioFile = workDir.appendingPathComponent("source_audio.bin")
        try FileManager.default.moveItem(at: downloadTmp, to: audioFile)
        let fileSize = (try FileManager.default.attributesOfItem(atPath: audioFile.path)[.size] as? NSNumber)?.intValue ?? 0
        print("LIVE_DOWNLOAD bytes=\(fileSize)")
        XCTAssertGreaterThan(fileSize, 100_000)

        // 从 40s 起截 16 秒（覆盖 40..56s），转成 8000Hz 单声道 f32le
        let pcmFile = workDir.appendingPathComponent("slice_40_16s.f32")
        try await runFFmpeg(arguments: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-ss", "40", "-t", "16", "-i", audioFile.path,
            "-vn", "-ac", "1", "-ar", "8000",
            "-f", "f32le", pcmFile.path
        ])
        let pcmData = try Data(contentsOf: pcmFile)
        let pcm = floatArray(fromData: pcmData)
        print("LIVE_PCM_TOTAL samples=\(pcm.count) seconds=\(Double(pcm.count) / 8000.0)")
        XCTAssertGreaterThanOrEqual(pcm.count, 48000 * 2 + 8000)

        // 从同一段连续音频中切：3 秒起点 [0s(40s), 5s(45s), 8s(48s)]；6 秒起点 [2s(42s), 7s(47s)]
        let threeSecStarts: [Int] = [0, 40000, 64000]
        let sixSecStarts: [Int] = [16000, 56000]

        let fingerprinter = WasmFingerprinter(assetDirectory: Self.assetDir)
        defer { fingerprinter.shutdown() }
        let repo = AudioMatchRepository(client: client)

        var matched6 = false
        var matched3 = false
        var bestRaw: [RawAudioMatch] = []

        for (idx, start) in sixSecStarts.enumerated() {
            let slice = Array(pcm[start..<(start + 48000)])
            XCTAssertEqual(slice.count, 48000)
            let rms = AudioMatchProtocol.rms(slice)
            XCTAssertFalse(AudioMatchProtocol.isSilentInput(slice), "6s 切片不应静音")
            let fp = try await fingerprinter.generate(samples: slice)
            let raw = try await repo.matchFingerprint(fingerprint: fp, durationSeconds: 6)
            for (i, item) in raw.enumerated() {
                print("LIVE_MATCH duration=6 sliceIndex=\(idx) rms=\(String(format: "%.4f", rms)) rank=\(i) songId=\(item.songId) title=\(item.title) artist=\(item.artistText) album=\(item.albumText) startTimeMs=\(item.startTimeMs)")
            }
            let hit = raw.contains(where: { $0.songId == chosenSongId })
            print("LIVE_HIT duration=6 sliceIndex=\(idx) containsTarget=\(hit)")
            if hit {
                matched6 = true
                bestRaw = raw
                break
            }
        }

        for (idx, start) in threeSecStarts.enumerated() {
            let slice = Array(pcm[start..<(start + 24000)])
            XCTAssertEqual(slice.count, 24000)
            let rms = AudioMatchProtocol.rms(slice)
            guard !AudioMatchProtocol.isSilentInput(slice) else { continue }
            let fp = try await fingerprinter.generate(samples: slice)
            let raw = try await repo.matchFingerprint(fingerprint: fp, durationSeconds: 3)
            for (i, item) in raw.enumerated() {
                print("LIVE_MATCH duration=3 sliceIndex=\(idx) rms=\(String(format: "%.4f", rms)) rank=\(i) songId=\(item.songId) title=\(item.title) artist=\(item.artistText) album=\(item.albumText) startTimeMs=\(item.startTimeMs)")
            }
            let hit = raw.contains(where: { $0.songId == chosenSongId })
            print("LIVE_HIT duration=3 sliceIndex=\(idx) containsTarget=\(hit)")
            if hit {
                matched3 = true
                if bestRaw.isEmpty { bestRaw = raw }
                break
            }
        }

        XCTAssertTrue(matched6 || matched3, "3 秒或 6 秒候选列表至少一个必须包含原曲 songId=\(chosenSongId)")

        let hydrated = await repo.hydrateTracks(raw: bestRaw)
        for (i, t) in hydrated.enumerated() {
            print("LIVE_HYDRATED rank=\(i) id=\(t.song.id) name=\(t.song.name) artists=\(t.song.artistsText) cover=\(t.song.coverUrl ?? "nil") durationMs=\(t.song.durationMs) startTimeMs=\(t.startTimeMs)")
        }
        XCTAssertEqual(hydrated.count, bestRaw.count)
        XCTAssertTrue(hydrated.contains(where: { $0.song.id == chosenSongId }))
        print("LIVE_SUMMARY targetSongId=\(chosenSongId) matched6=\(matched6) matched3=\(matched3)")
    }
}
