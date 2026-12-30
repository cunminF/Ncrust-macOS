import AVFoundation
import CoreMedia
import Foundation
import NcrustCore
import NcrustNetwork

public func qualityDisplayName(_ level: String?) -> String {
    switch level {
    case "standard": return "压缩"
    case "higher": return "较好"
    case "exhigh": return "更好"
    case "lossless": return "无损"
    case "hires": return "高解析"
    case "jyeffect": return "高清环绕声"
    case "dolby": return "杜比全景声"
    default: return level ?? ""
    }
}

public func qualityDisplayName(forIndex index: Int) -> String {
    qualityDisplayName(QualityLadder.preferenceLevel(index: min(6, max(0, index))))
}

public func entitlementReasonText(_ reason: EntitlementReason) -> String {
    switch reason {
    case .vip: return "需要开通会员（VIP）"
    case .album: return "需要购买数字专辑"
    case .login: return "需要登录账号"
    case .copyright: return "因版权原因暂无法播放"
    case .unknown: return "暂无可用播放资源"
    }
}

@MainActor
@Observable
final class PlayerEngine {
    let client: NcmAPIClient
    @ObservationIgnored private let persistence: AppPersistence

    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private var nowPlaying: NowPlayingController?

    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var currentItemObservation: NSKeyValueObservation?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var failEndObserver: NSObjectProtocol?

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var lyricsTask: Task<Void, Never>?
    @ObservationIgnored private var infinityTask: Task<Void, Never>?
    @ObservationIgnored private var readinessWatchdog: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    // MARK: - 可观察 UI 状态

    private(set) var queueLogic: QueueLogic<Song> = QueueLogic<Song>(idKey: \.id)
    private(set) var fmMode: Bool = false
    var isPlaying: Bool = false
    var isBuffering: Bool = false
    var positionMs: Int64 = 0
    var durationMs: Int64 = 0
    var volume: Double = 0.85 {
        didSet {
            let clamped = min(1.0, max(0.0, volume))
            if clamped != volume { volume = clamped }
            player.volume = Float(volume)
            onVolumeChanged(volume)
        }
    }
    var currentQualityLevel: String?
    var requestedLevel: String = "lossless"
    var isTrial: Bool = false
    var isLocalPlayback: Bool = false
    var localFormatLabel: String?
    var noticeMessage: String?
    var lyrics: [LrcLine] = []
    var sourceId: String = ""
    var sourceTitle: String = ""
    var lyricsOffsetMs: Int64 = 0
    @ObservationIgnored private var isSeeking = false

    // MARK: - 跨模块钩子（AppModel 在启动和绑定离线下载时注入）

    @ObservationIgnored var localCoverLookup: (Int64) -> URL? = { _ in nil }
    @ObservationIgnored var onLocalPlaybackError: (Int64) -> Void = { _ in }
    @ObservationIgnored var sessionValidProvider: () -> Bool = { false }
    @ObservationIgnored var settingsProvider: () -> AppSettings = { AppSettings() }
    @ObservationIgnored var onVolumeChanged: (Double) -> Void = { _ in }
    @ObservationIgnored var onQualityPreferenceChanged: ((Int) -> Void)? = nil

    // MARK: - 内部运行时状态

    @ObservationIgnored private var currentPlayerItem: AVPlayerItem?
    @ObservationIgnored private var currentTrackToken = UUID()
    @ObservationIgnored private var currentTryLevel: String = "lossless"
    @ObservationIgnored private var completionReported = false
    @ObservationIgnored private var startReported = false
    @ObservationIgnored private var failedLevels: Set<String> = []
    @ObservationIgnored private var retriedLocalForCurrentSong = false
    @ObservationIgnored private var retriedSameURLForCurrentSong = false
    @ObservationIgnored private var trialNotifiedSongs: Set<Int64> = []
    @ObservationIgnored private var cappedNotifiedSongs: Set<Int64> = []
    @ObservationIgnored private var autoSkippedSongIds: Set<Int64> = []
    @ObservationIgnored private var restoredResumePositionMs: Int64 = 0
    @ObservationIgnored private var pendingSeekOnReadyMs: Int64? = nil
    @ObservationIgnored private var lastSessionPersistAt: Date = .distantPast
    @ObservationIgnored private var infinityPendingPlay = false

    @ObservationIgnored private var preloadedItem: AVPlayerItem?
    @ObservationIgnored private var preloadedSong: Song?
    @ObservationIgnored private var preloadedResult: SongURLResult?
    @ObservationIgnored private var preloadedLocalCover: URL?
    @ObservationIgnored private var isSchedulingPreload = false

    init(client: NcmAPIClient, persistence: AppPersistence) {
        self.client = client
        self.persistence = persistence
        self.nowPlaying = NowPlayingController(engine: self, urlSession: client.urlSession)
        setupPlayerObservers()
    }

    // MARK: - 计算属性

    var currentSong: Song? { queueLogic.currentSong }
    var queue: [Song] { queueLogic.queue }
    var currentIndex: Int { queueLogic.currentIndex }
    var mode: QueueMode { queueLogic.mode }

    var canGoPrevious: Bool {
        !queue.isEmpty && mode != .infinity
    }

    var activeLyricIndex: Int? {
        guard !lyrics.isEmpty else { return nil }
        let target = positionMs + lyricsOffsetMs
        var lo = 0
        var hi = lyrics.count - 1
        var answer: Int? = nil
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lyrics[mid].timeMs <= target {
                answer = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return answer
    }

    var qualityBadgeText: String? {
        if isLocalPlayback {
            if let ext = localFormatLabel, !ext.isEmpty {
                return "本地·\(ext)"
            }
            return "本地文件"
        }
        guard let lv = currentQualityLevel else { return nil }
        return qualityDisplayName(lv)
    }

    // MARK: - 初始化与观察者

    private func setupPlayerObservers() {
        player.volume = Float(volume)

        currentItemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, change in
            guard let newItem = change.newValue ?? nil else { return }
            Task { @MainActor in
                self?.handlePlayerCurrentItemChanged(newItem)
            }
        }

        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, change in
            let rate = change.newValue ?? 0
            Task { @MainActor in
                guard let self else { return }
                let nowPlayingFlag = rate != 0
                if self.isPlaying != nowPlayingFlag {
                    self.isPlaying = nowPlayingFlag
                    self.persistSessionIfNeeded(force: true)
                    self.refreshNowPlaying()
                }
            }
        }

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.handleTimeUpdate(seconds: CMTimeGetSeconds(time))
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor in
                self?.handleItemEnded(item)
            }
        }

        failEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let item = note.object as? AVPlayerItem else { return }
            Task { @MainActor in
                self?.handleItemFailed(item)
            }
        }
    }

    private func handlePlayerCurrentItemChanged(_ newItem: AVPlayerItem) {
        // 仅在 gapless 预载项真正无缝切入时，按歌曲 ID 回查并同步队列索引。
        if newItem === currentPlayerItem { return }
        if newItem === preloadedItem, let song = preloadedSong, let result = preloadedResult {
            let idx = queueLogic.queue.firstIndex(where: { $0.id == song.id }) ?? (queueLogic.currentIndex + 1)
            queueLogic.playFrom(idx)
            if mode != .single && mode != .cycle && mode != .shuffle {
                // 非特殊模式保留当前 mode（仅修正索引）
            }
            currentPlayerItem = newItem
            clearPreloadState()
            applyPlaybackMetadata(song: song, result: result, entitlement: nil, isLocal: result.isLocal)
            attachStatusObservation(to: newItem, song: song, token: currentTrackToken, autoPlay: true, initialSeekMs: 0)
            sourceDidChangeTrack()
        }
    }

    private func handleTimeUpdate(seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        if isSeeking { return }
        let ms = Int64(seconds * 1000)
        positionMs = ms

        if currentPlayerItem != nil, let itemDur = currentPlayerItem?.duration, itemDur.isNumeric, CMTimeGetSeconds(itemDur).isFinite, itemDur.value > 0 {
            let dms = Int64(CMTimeGetSeconds(itemDur) * 1000)
            if dms > 0 { durationMs = dms }
        }

        if isPlaying, !isTrial, !completionReported, durationMs > 0 {
            if PlayReportEncoder.reachedCompletion(positionMs: positionMs, durationMs: durationMs) {
                reportCompletionPlay()
            }
        }

        if isPlaying, settingsProvider().gaplessPlayback {
            maybeScheduleGaplessPreload()
        }

        if isPlaying {
            persistSessionIfNeeded(force: false)
        }
    }

    private func handleItemEnded(_ item: AVPlayerItem) {
        guard item === currentPlayerItem else { return }
        // 若 gapless 已无缝切到下一首，currentPlayerItem 已经变化，不会进这里。
        reportCompletionPlay()
        playNext(natural: true)
    }

    private func handleItemFailed(_ item: AVPlayerItem) {
        guard item === currentPlayerItem else { return }
        handlePlaybackError()
    }

    // MARK: - 队列操作（公开给 UI 和菜单）

    func replaceQueueAndPlay(
        songs: [Song],
        startId: Int64? = nil,
        startIndex: Int? = nil,
        sourceId: String = "",
        sourceTitle: String = "",
        fromFM: Bool = false
    ) {
        var seen = Set<Int64>()
        let unique = songs.filter { $0.id > 0 && seen.insert($0.id).inserted }
        guard !unique.isEmpty else { return }

        var targetIndex = 0
        if let startId, let idx = unique.firstIndex(where: { $0.id == startId }) {
            targetIndex = idx
        } else if let startIndex {
            targetIndex = min(max(0, startIndex), unique.count - 1)
        }

        let nextMode: QueueMode
        if fromFM {
            nextMode = .infinity
            fmMode = true
        } else {
            fmMode = false
            nextMode = (mode == .infinity) ? .cycle : mode
        }

        replaceQueue(
            uniqueSongs: unique,
            startIndex: targetIndex,
            nextMode: nextMode,
            nextFmMode: fromFM,
            sourceId: sourceId,
            sourceTitle: sourceTitle
        )
        playFromCurrentIndex(userInitiated: true)
    }

    /// 仅更新队列状态与索引、不启动播放（供需要纯队列编排的调用方与单测使用）。
    func replaceQueue(
        uniqueSongs unique: [Song],
        startIndex targetIndex: Int,
        nextMode: QueueMode,
        nextFmMode: Bool,
        sourceId: String,
        sourceTitle: String
    ) {
        queueLogic = QueueLogic(queue: unique, currentIndex: targetIndex, mode: nextMode, idOf: { $0.id })
        fmMode = nextFmMode
        self.sourceId = sourceId
        self.sourceTitle = sourceTitle
        autoSkippedSongIds.removeAll()
        persistSessionIfNeeded(force: true)
    }

    func playNow(song: Song) {
        autoSkippedSongIds.removeAll()
        if queueLogic.queue.isEmpty {
            queueLogic.replace([song])
            sourceId = ""
            sourceTitle = "单曲播放"
        } else {
            queueLogic.playSong(song)
        }
        fmMode = false
        if mode == .infinity { queueLogic.mode = .cycle }
        persistSessionIfNeeded(force: true)
        playFromCurrentIndex(userInitiated: true)
    }

    /// 识曲结果「从匹配位置播放」：立即从原曲对应毫秒位置开始播放，不上传试听噪音之外的标记。
    func playFromOffset(song: Song, startTimeMs: Int64) {
        autoSkippedSongIds.removeAll()
        if queueLogic.queue.isEmpty {
            queueLogic.replace([song])
            sourceId = ""
            sourceTitle = "识曲播放"
        } else {
            queueLogic.playSong(song)
        }
        fmMode = false
        if mode == .infinity { queueLogic.mode = .cycle }
        persistSessionIfNeeded(force: true)
        startLoading(song: song, autoPlay: true, initialSeekMs: max(0, startTimeMs), userInitiated: true)
    }

    func insertNext(song: Song) {
        let wasEmpty = queueLogic.queue.isEmpty
        queueLogic.insertNext(song)
        persistSessionIfNeeded(force: true)
        if wasEmpty {
            sourceTitle = "队列播放"
            playFromCurrentIndex(userInitiated: true)
        } else {
            showNotice("已加入下一首播放")
        }
    }

    func appendToQueue(song: Song) {
        let wasEmpty = queueLogic.queue.isEmpty
        queueLogic.append(song)
        persistSessionIfNeeded(force: true)
        if wasEmpty {
            sourceTitle = "队列播放"
            playFromCurrentIndex(userInitiated: true)
        } else {
            showNotice("已加入播放队列")
        }
    }

    func insertNextBatch(_ songs: [Song]) {
        guard !songs.isEmpty else { return }
        let wasEmpty = queueLogic.queue.isEmpty
        queueLogic.insertAllNext(songs)
        persistSessionIfNeeded(force: true)
        if wasEmpty {
            sourceTitle = "队列播放"
            playFromCurrentIndex(userInitiated: true)
        } else {
            showNotice("已将 \(songs.count) 首插入下一首播放")
        }
    }

    func clearQueue() {
        queueLogic = QueueLogic<Song>(idKey: \.id)
        stopPlayback()
    }

    func appendAllToQueue(songs: [Song]) {
        guard !songs.isEmpty else { return }
        let wasEmpty = queueLogic.queue.isEmpty
        queueLogic.appendAll(songs)
        persistSessionIfNeeded(force: true)
        if wasEmpty {
            sourceTitle = "队列播放"
            playFromCurrentIndex(userInitiated: true)
        } else {
            showNotice("已将 \(songs.count) 首加入队列")
        }
    }

    func playFromQueue(index: Int) {
        guard queueLogic.queue.indices.contains(index) else { return }
        autoSkippedSongIds.removeAll()
        queueLogic.playFrom(index)
        persistSessionIfNeeded(force: true)
        playFromCurrentIndex(userInitiated: true)
    }

    func removeFromQueue(at index: Int) {
        guard queueLogic.queue.indices.contains(index) else { return }
        let removedCurrent = index == queueLogic.currentIndex
        queueLogic.remove(at: index)
        if queueLogic.queue.isEmpty {
            stopPlayback()
        } else if removedCurrent {
            persistSessionIfNeeded(force: true)
            playFromCurrentIndex(userInitiated: false)
            return
        }
        persistSessionIfNeeded(force: true)
    }

    func moveInQueue(from: Int, to: Int) {
        guard queueLogic.queue.indices.contains(from), to >= 0, to <= queueLogic.queue.count else { return }
        queueLogic.move(from: from, to: to)
        persistSessionIfNeeded(force: true)
    }

    func cycleUserMode() {
        // CYCLE → SINGLE → SHUFFLE → LINE → CYCLE（INFINITY 由「无限播放」单独进入）
        let order: [QueueMode] = [.cycle, .single, .shuffle, .line]
        let next: QueueMode
        if let idx = order.firstIndex(of: mode) {
            next = order[(idx + 1) % order.count]
        } else {
            next = .cycle
        }
        queueLogic.mode = next
        if next != .infinity { fmMode = false }
        persistSessionIfNeeded(force: true)
        showNotice("播放模式：\(modeDisplayName(next))")
    }

    func setMode(_ newMode: QueueMode) {
        queueLogic.mode = newMode
        if newMode != .infinity { fmMode = false }
        persistSessionIfNeeded(force: true)
    }

    func enableInfinityMode() {
        fmMode = false
        queueLogic.mode = .infinity
        persistSessionIfNeeded(force: true)
        showNotice("已开启无限播放：播完队列后按相似歌曲续播")
    }

    func startPersonalFM() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let songs = try await self.client.getPersonalFm()
                guard !songs.isEmpty else {
                    self.showNotice("私人 FM 暂时无可用歌曲，请确认已登录")
                    return
                }
                self.replaceQueueAndPlay(
                    songs: songs,
                    startIndex: 0,
                    sourceId: "",
                    sourceTitle: "私人 FM",
                    fromFM: true
                )
            } catch {
                self.showNotice("私人 FM 加载失败：\(error.localizedDescription)")
            }
        }
    }

    static func modeDisplayName(_ mode: QueueMode) -> String {
        switch mode {
        case .cycle: return "列表循环"
        case .single: return "单曲循环"
        case .shuffle: return "随机播放"
        case .line: return "顺序播放"
        case .infinity: return "无限播放"
        }
    }

    func modeDisplayName(_ mode: QueueMode) -> String { Self.modeDisplayName(mode) }

    // MARK: - 播放控制

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        if queueLogic.queue.isEmpty { return }
        if player.currentItem == nil {
            playFromCurrentIndex(userInitiated: false)
            return
        }
        if durationMs > 0, positionMs >= durationMs - 400 {
            seek(toSeconds: 0)
        }
        player.play()
        isPlaying = true
        refreshNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
        persistSessionIfNeeded(force: true)
        refreshNowPlaying()
    }

    func stopPlayback() {
        loadTask?.cancel()
        lyricsTask?.cancel()
        infinityTask?.cancel()
        readinessWatchdog?.cancel()
        clearPreloadState()
        player.pause()
        player.removeAllItems()
        currentPlayerItem = nil
        isPlaying = false
        isBuffering = false
        positionMs = 0
        durationMs = 0
        lyrics = []
        persistSessionIfNeeded(force: true)
        refreshNowPlaying()
    }

    func playNext(natural: Bool = false) {
        if !natural { autoSkippedSongIds.removeAll() }

        if mode == .single && natural {
            seek(toSeconds: 0)
            player.play()
            return
        }

        if let nextSong = queueLogic.next(natural: natural) {
            let _ = nextSong
            persistSessionIfNeeded(force: true)
            playFromCurrentIndex(userInitiated: !natural)
        } else {
            if mode == .infinity || fmMode {
                launchInfinity(shouldStartPlaying: true)
            } else if mode == .line {
                pause()
            }
        }
    }

    func playPrevious() {
        if let prev = queueLogic.previous() {
            if prev.id == currentPlayerSongId() && mode == .single {
                seek(toSeconds: 0)
                player.play()
                return
            }
            persistSessionIfNeeded(force: true)
            playFromCurrentIndex(userInitiated: true)
        } else {
            if mode == .single {
                seek(toSeconds: 0)
            }
            // INFINITY 禁止回退（queueLogic.previous 已返回 nil）
        }
    }

    func seek(toMs ms: Int64) {
        seek(toSeconds: Double(ms) / 1000.0)
    }

    func seek(toSeconds seconds: Double) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        guard player.currentItem != nil else { return }
        let time = CMTime(seconds: clamped, preferredTimescale: 1000)
        isSeeking = true
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.isSeeking = false }
        }
        positionMs = Int64(clamped * 1000)
        refreshNowPlaying()
    }

    private func currentPlayerSongId() -> Int64? { currentSong?.id }

    // MARK: - 曲目加载与取链

    private func playFromCurrentIndex(userInitiated: Bool) {
        guard queueLogic.currentIndex >= 0, queueLogic.currentIndex < queueLogic.queue.count else { return }
        let song = queueLogic.queue[queueLogic.currentIndex]
        startLoading(song: song, autoPlay: true, initialSeekMs: 0, userInitiated: userInitiated)
    }

    func restoreSessionIfPresent() {
        guard let saved = persistence.loadPlaybackSession(), !saved.queue.isEmpty else { return }
        let validIndex = saved.currentIndex >= 0 && saved.currentIndex < saved.queue.count ? saved.currentIndex : 0
        queueLogic = QueueLogic(
            queue: saved.queue,
            currentIndex: validIndex,
            mode: saved.mode,
            shuffledIndices: saved.shuffledIndices.isEmpty ? nil : saved.shuffledIndices,
            shuffledPosition: saved.shuffledPosition,
            idOf: { $0.id }
        )
        fmMode = saved.fmMode
        restoredResumePositionMs = max(0, saved.positionMs)
        guard let song = queueLogic.currentSong else { return }
        let token = UUID()
        currentTrackToken = token
        Task { [weak self] in
            guard let self else { return }
            await self.loadAndInstall(song: song, autoPlay: false, initialSeekMs: self.restoredResumePositionMs, token: token, silentErrors: true)
        }
    }

    func prepareSessionForTermination() {
        pause()
        persistSessionIfNeeded(force: true)
    }

    private func startLoading(song: Song, autoPlay: Bool, initialSeekMs: Int64, userInitiated: Bool) {
        loadTask?.cancel()
        clearPreloadState()
        readinessWatchdog?.cancel()

        let token = UUID()
        currentTrackToken = token
        completionReported = false
        startReported = false
        failedLevels.removeAll()
        retriedLocalForCurrentSong = false
        retriedSameURLForCurrentSong = false

        loadTask = Task { [weak self] in
            guard let self else { return }
            await self.loadAndInstall(song: song, autoPlay: autoPlay, initialSeekMs: initialSeekMs, token: token, silentErrors: false)
        }
    }

    private func loadAndInstall(
        song: Song,
        autoPlay: Bool,
        initialSeekMs: Int64,
        token: UUID,
        silentErrors: Bool
    ) async {
        isBuffering = true
        positionMs = max(0, initialSeekMs)
        durationMs = song.durationMs
        isLocalPlayback = false
        isTrial = false

        loadLyrics(forSongId: song.id, token: token)
        refreshNowPlaying()

        let levelPref = settingsProvider().qualityIndex
        let level = QualityLadder.preferenceLevel(index: levelPref)
        requestedLevel = level

        let result = await client.fetchSongURL(songId: song.id, level: level, privilege: song.privilege)
        guard !Task.isCancelled, token == currentTrackToken else { return }

        let entitlement = classifyPlayback(
            requestedLevel: result.requestedLevel,
            sessionValid: sessionValidProvider(),
            item: result.item,
            privilege: song.privilege
        )

        guard let playerURL = result.preferredAVPlayerURL else {
            isBuffering = false
            await handleUnavailable(song: song, entitlement: entitlement, token: token, silentErrors: silentErrors)
            return
        }

        let localFlag = result.isLocal
        if !localFlag {
            switch entitlement {
            case .unavailable:
                isBuffering = false
                await handleUnavailable(song: song, entitlement: entitlement, token: token, silentErrors: silentErrors)
                return
            case .trial(let seconds, let reason):
                if !settingsProvider().trialPlaybackEnabled {
                    isBuffering = false
                    if !silentErrors { showNotice("已跳过试听片段：\(entitlementReasonText(reason))") }
                    autoAdvanceAfterFailure(song: song, token: token)
                    return
                }
                isTrial = true
                if !trialNotifiedSongs.contains(song.id) {
                    trialNotifiedSongs.insert(song.id)
                    if !silentErrors { showNotice("试听片段（约 \(seconds) 秒）：\(entitlementReasonText(reason))") }
                }
            case .full(let capped, let cappedTo, _):
                isTrial = false
                if capped, let cappedTo, !cappedNotifiedSongs.contains(song.id) {
                    cappedNotifiedSongs.insert(song.id)
                    if !silentErrors { showNotice("账号权限音质已调整为 \(qualityDisplayName(cappedTo))") }
                }
            }
        } else {
            isTrial = false
        }

        let item = AVPlayerItem(asset: AVURLAsset(url: playerURL))
        applyPlaybackMetadata(song: song, result: result, entitlement: entitlement, isLocal: localFlag)

        clearPreloadState()
        if player.currentItem != nil {
            player.replaceCurrentItem(with: item)
        } else {
            player.insert(item, after: nil)
        }
        currentPlayerItem = item

        attachStatusObservation(to: item, song: song, token: token, autoPlay: autoPlay, initialSeekMs: initialSeekMs)
        if initialSeekMs > 0 {
            restoredResumePositionMs = initialSeekMs
        }
        if settingsProvider().gaplessPlayback {
            // ready 后再预载
        }
        refreshNowPlaying()
    }

    private func applyPlaybackMetadata(song: Song, result: SongURLResult, entitlement: PlaybackEntitlement?, isLocal: Bool) {
        isLocalPlayback = isLocal
        currentQualityLevel = isLocal ? result.actualLevel : (result.actualLevel ?? result.requestedLevel)
        if let url = result.localFileURL {
            localFormatLabel = url.pathExtension.uppercased()
        } else {
            localFormatLabel = nil
        }
        durationMs = song.durationMs > 0 ? song.durationMs : durationMs
    }

    private func attachStatusObservation(
        to item: AVPlayerItem,
        song: Song,
        token: UUID,
        autoPlay: Bool,
        initialSeekMs: Int64
    ) {
        itemStatusObservation?.invalidate()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self, weak item] _, _ in
            guard let item else { return }
            Task { @MainActor in
                guard let self, item === self.currentPlayerItem else { return }
                switch item.status {
                case .readyToPlay:
                    self.readinessWatchdog?.cancel()
                    self.isBuffering = false
                    if let itemDuration = item.duration as CMTime?, itemDuration.isNumeric, CMTimeGetSeconds(itemDuration).isFinite {
                        let dms = Int64(CMTimeGetSeconds(itemDuration) * 1000)
                        if dms > 0 { self.durationMs = dms }
                    }
                    if initialSeekMs > 0 {
                        self.seek(toMs: initialSeekMs)
                    }
                    if autoPlay {
                        self.player.play()
                        self.isPlaying = true
                    } else {
                        self.player.pause()
                        self.isPlaying = false
                    }
                    self.notifyTrackStarted(song: song)
                    if self.settingsProvider().gaplessPlayback {
                        self.maybeScheduleGaplessPreload()
                    }
                    self.refreshNowPlaying()
                case .failed:
                    self.isBuffering = false
                    self.handlePlaybackError()
                case .unknown:
                    self.isBuffering = true
                    self.armReadinessWatchdog(song: song, token: token, item: item)
                @unknown default:
                    break
                }
            }
        }
    }

    private func armReadinessWatchdog(song: Song, token: UUID, item: AVPlayerItem) {
        readinessWatchdog?.cancel()
        readinessWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, token == self.currentTrackToken, item === self.currentPlayerItem, item.status == .unknown else { return }
                self.handlePlaybackError()
            }
        }
    }

    private func handleUnavailable(song: Song, entitlement: PlaybackEntitlement, token: UUID, silentErrors: Bool) async {
        let reasonText: String
        if case .unavailable(let reason) = entitlement {
            reasonText = entitlementReasonText(reason)
        } else if case .trial(let seconds, let reason) = entitlement {
            reasonText = "仅可试听 \(seconds) 秒（\(entitlementReasonText(reason))）"
        } else {
            reasonText = "无法获取播放地址"
        }
        if !silentErrors {
            showNotice("\(song.name)：\(reasonText)")
        }
        autoAdvanceAfterFailure(song: song, token: token)
    }

    /// 无版权/不可用/全部档位失败时按队列自动跳歌，带单轮预算防止整队坏歌死循环（绝不 outer/url 兜底）。
    private func autoAdvanceAfterFailure(song: Song, token: UUID) {
        guard token == currentTrackToken else { return }
        autoSkippedSongIds.insert(song.id)
        if autoSkippedSongIds.count >= max(1, queueLogic.queue.count) {
            pause()
            isBuffering = false
            showNotice("队列中暂无可播放的歌曲")
            return
        }
        // 沿用当前播放位置推进下一首（natural=true 让单曲循环不在坏歌上原地打转：
        // 若是 SINGLE 模式跳歌用手动步进避免单曲死循环）
        playNext(natural: mode != .single)
    }

    private func handlePlaybackError() {
        guard let song = currentSong else { return }
        let token = currentTrackToken
        let resumeMs = positionMs

        if isLocalPlayback, !retriedLocalForCurrentSong {
            retriedLocalForCurrentSong = true
            onLocalPlaybackError(song.id)
            Task { [weak self] in
                guard let self else { return }
                await self.loadAndInstall(song: song, autoPlay: true, initialSeekMs: resumeMs, token: token, silentErrors: false)
            }
            return
        }

        // 同档重试一次（CDN 签名 URL 过期/抖动常在此恢复）
        if !retriedSameURLForCurrentSong, !isLocalPlayback {
            retriedSameURLForCurrentSong = true
            Task { [weak self] in
                guard let self else { return }
                await self.loadAndInstall(song: song, autoPlay: true, initialSeekMs: resumeMs, token: token, silentErrors: false)
            }
            return
        }

        // 音质降档：固定顺序 dolby, jyeffect, hires, lossless, exhigh, higher, standard
        failedLevels.insert(currentTryLevel)
        var probe = currentTryLevel
        var nextLevel: String? = QualityLadder.retryNext(currentLevel: probe)
        while let candidate = nextLevel, failedLevels.contains(candidate) {
            probe = candidate
            nextLevel = QualityLadder.retryNext(currentLevel: probe)
        }

        guard let downgradeLevel = nextLevel else {
            isBuffering = false
            autoAdvanceAfterFailure(song: song, token: token)
            return
        }

        currentTryLevel = downgradeLevel
        showNotice("播放异常，已降档到 \(qualityDisplayName(downgradeLevel)) 重试")
        Task { [weak self] in
            guard let self else { return }
            await self.loadAtSpecificLevel(song: song, level: downgradeLevel, resumeMs: resumeMs, token: token)
        }
    }

    private func loadAtSpecificLevel(song: Song, level: String, resumeMs: Int64, token: UUID, autoPlay: Bool = true) async {
        isBuffering = true
        let result = await client.fetchSongURL(songId: song.id, level: level, privilege: song.privilege)
        guard !Task.isCancelled, token == currentTrackToken else { return }
        guard let url = result.preferredAVPlayerURL, !result.isTrial || settingsProvider().trialPlaybackEnabled else {
            failedLevels.insert(level)
            handlePlaybackError()
            return
        }
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        applyPlaybackMetadata(song: song, result: result, entitlement: nil, isLocal: result.isLocal)
        currentTryLevel = result.actualLevel ?? level
        isTrial = result.isTrial
        currentPlayerItem = item
        if player.currentItem != nil {
            player.replaceCurrentItem(with: item)
        } else {
            player.insert(item, after: nil)
        }
        attachStatusObservation(to: item, song: song, token: token, autoPlay: autoPlay, initialSeekMs: resumeMs)
        refreshNowPlaying()
    }

    private func notifyTrackStarted(song: Song) {
        guard !startReported else { return }
        startReported = true
        Task { await client.reportStartPlay(songId: song.id, sourceId: sourceId, isTrial: isTrial) }
    }

    private func reportCompletionPlay() {
        guard !completionReported, let song = currentSong else { return }
        completionReported = true
        let pid = song.id
        let pos = positionMs
        let src = sourceId
        let trial = isTrial
        Task {
            await client.reportPlayComplete(songId: pid, playedMs: pos, sourceId: src, isTrial: trial)
        }
    }

    // MARK: - Gapless 预载（仅用户显式开启且非 SHUFFLE/INFINITY 时预载 AVPlayerItem）

    private func maybeScheduleGaplessPreload() {
        guard !isSchedulingPreload, preloadedItem == nil else { return }
        guard mode == .cycle || mode == .line else { return }
        guard durationMs > 0, durationMs - positionMs <= 60_000 else { return }
        let nextIndex: Int
        if mode == .cycle {
            nextIndex = (currentIndex + 1) % max(1, queueLogic.queue.count)
        } else {
            guard currentIndex < queueLogic.queue.count - 1 else { return }
            nextIndex = currentIndex + 1
        }
        guard queueLogic.queue.indices.contains(nextIndex) else { return }
        let nextSong = queueLogic.queue[nextIndex]
        guard nextSong.id != currentSong?.id || queueLogic.queue.count == 1 else { return }
        guard nextSong.id != currentSong?.id else { return }

        isSchedulingPreload = true
        let token = currentTrackToken
        Task { [weak self] in
            guard let self else { return }
            defer { self.isSchedulingPreload = false }
            let level = QualityLadder.preferenceLevel(index: self.settingsProvider().qualityIndex)
            let result = await self.client.fetchSongURL(songId: nextSong.id, level: level, privilege: nextSong.privilege)
            guard !Task.isCancelled, token == self.currentTrackToken, self.settingsProvider().gaplessPlayback else { return }
            guard let url = result.preferredAVPlayerURL, !result.isTrial, !result.isLocal || result.localFileURL != nil else { return }
            let item = AVPlayerItem(asset: AVURLAsset(url: url))
            self.player.insert(item, after: self.player.currentItem)
            self.preloadedItem = item
            self.preloadedSong = nextSong
            self.preloadedResult = result
            self.preloadedLocalCover = result.isLocal ? self.localCoverLookup(nextSong.id) : nil
        }
    }

    private func clearPreloadState() {
        if let item = preloadedItem {
            if player.items().contains(where: { $0 === item }) {
                player.remove(item)
            }
        }
        preloadedItem = nil
        preloadedSong = nil
        preloadedResult = nil
        preloadedLocalCover = nil
    }

    // MARK: - 无限播放续歌（对齐 launchInfinity）

    func launchInfinity(shouldStartPlaying: Bool) {
        guard queueLogic.queue.count > 0 else {
            // 队列为空时也允许直接拉 FM 启动无限流
            Task { [weak self] in
                guard let self, let songs = try? await self.client.getPersonalFm(), !songs.isEmpty else { return }
                self.replaceQueueAndPlay(songs: songs, startIndex: 0, sourceTitle: "无限续播", fromFM: true)
            }
            return
        }
        if infinityTask != nil {
            if shouldStartPlaying { infinityPendingPlay = true }
            return
        }

        let seed = currentSong ?? queueLogic.queue.last!
        let existingIds = Set(queueLogic.queue.map(\.id))
        let fromFm = fmMode
        let shouldPlayFlag = shouldStartPlaying || (!isPlaying && positionMs >= max(0, durationMs - 1500))

        infinityTask = Task { [weak self] in
            guard let self else { return }
            defer { self.infinityTask = nil }

            var primary: [Song]
            if fromFm {
                primary = (try? await self.client.getPersonalFm()) ?? []
            } else {
                primary = await self.client.getSimilarSongs(songId: seed.id, limit: 20)
            }
            if Task.isCancelled { return }

            var seen = existingIds
            var filteredPrimary: [Song] = []
            for s in primary where s.id > 0 && seen.insert(s.id).inserted {
                filteredPrimary.append(s)
            }

            var continuation = filteredPrimary
            if continuation.isEmpty {
                let daily = (try? await self.client.getDailyRecommendSongs()) ?? []
                if !Task.isCancelled {
                    for s in daily where s.id > 0 && seen.insert(s.id).inserted {
                        continuation.append(s)
                    }
                }
            }
            guard !Task.isCancelled else { return }

            guard !continuation.isEmpty else {
                if shouldPlayFlag { self.pause() }
                self.showNotice("暂无更多相似歌曲可续播")
                return
            }

            let firstNewIndex = self.queueLogic.queue.count
            self.queueLogic.appendAll(continuation)
            self.persistSessionIfNeeded(force: true)

            let needPlay = shouldPlayFlag || self.infinityPendingPlay
            self.infinityPendingPlay = false
            if needPlay, self.queueLogic.queue.indices.contains(firstNewIndex) {
                self.queueLogic.playFrom(firstNewIndex)
                self.persistSessionIfNeeded(force: true)
                self.playFromCurrentIndex(userInitiated: false)
            } else {
                self.showNotice("已为无限播放补充 \(continuation.count) 首歌曲")
            }
        }
    }

    /// 切换偏好音质并立即在当前位置按新档位重新取流（播放态保持播放，暂停态保持暂停）。
    func changePreferredQuality(_ index: Int) {
        let clamped = min(6, max(0, index))
        onQualityPreferenceChanged?(clamped)
        let level = QualityLadder.preferenceLevel(index: clamped)
        requestedLevel = level
        guard let song = currentSong else { return }
        let wasPlaying = isPlaying
        let pos = positionMs
        let token = UUID()
        currentTrackToken = token
        failedLevels.removeAll()
        retriedSameURLForCurrentSong = false
        retriedLocalForCurrentSong = false
        showNotice("正在切换到 \(qualityDisplayName(level))…")
        Task { [weak self] in
            guard let self else { return }
            await self.loadAtSpecificLevel(song: song, level: level, resumeMs: pos, token: token, autoPlay: wasPlaying)
        }
    }

    // MARK: - 歌词

    private func loadLyrics(forSongId songId: Int64, token: UUID) {
        lyricsTask?.cancel()
        lyrics = []
        if let cached = persistence.cachedLyrics(songId: songId) {
            if token == currentTrackToken { lyrics = cached }
            return
        }
        lyricsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let raw = try await self.client.getLyric(songId: songId)
                guard !Task.isCancelled, token == self.currentTrackToken else { return }
                let merged = LrcParser.merge(lrc: raw.lrc, tlyric: raw.tlyric)
                self.persistence.storeLyrics(songId: songId, lines: merged)
                self.lyrics = merged
            } catch {
                // 歌词失败不影响播放；若缓存已有则保留缓存显示
            }
        }
    }

    // MARK: - 通知、持久化与 Now Playing

    func showNotice(_ text: String) {
        noticeMessage = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.noticeMessage = nil
            }
        }
    }

    func persistSessionIfNeeded(force: Bool) {
        let now = Date()
        if !force, now.timeIntervalSince(lastSessionPersistAt) < 5 { return }
        lastSessionPersistAt = now
        let snapshot = SavedPlaybackSession(
            queue: queueLogic.queue,
            currentIndex: queueLogic.currentIndex,
            mode: queueLogic.mode,
            fmMode: fmMode,
            shuffledIndices: queueLogic.shuffledIndices,
            shuffledPosition: queueLogic.shuffledPosition,
            positionMs: positionMs
        )
        persistence.savePlaybackSession(snapshot)
    }

    func refreshNowPlaying() {
        let coverURL = currentSong.flatMap { localCoverLookup($0.id) }
        nowPlaying?.refresh(
            song: currentSong,
            isPlaying: isPlaying,
            positionMs: positionMs,
            durationMs: durationMs,
            localCoverURL: coverURL
        )
    }

    private func sourceDidChangeTrack() {
        loadLyrics(forSongId: currentSong?.id ?? 0, token: currentTrackToken)
        completionReported = false
        startReported = false
        failedLevels.removeAll()
        retriedLocalForCurrentSong = false
        retriedSameURLForCurrentSong = false
        positionMs = 0
        isBuffering = false
        persistSessionIfNeeded(force: true)
        refreshNowPlaying()
    }
}
