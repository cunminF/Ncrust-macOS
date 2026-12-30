import AVFoundation
import CoreMedia
import Foundation
import NcrustCore
import NcrustNetwork
import Observation

final class LocalIndexBox: @unchecked Sendable {
    static let readabilityCacheTTLMs: Int64 = 20_000
    static let localErrorCooldownMs: Int64 = 60_000

    private let lock = NSLock()
    private var entries: [Int64: DownloadedEntry]
    private var readabilityCache: [Int64: (atMs: Int64, ok: Bool)] = [:]
    private var localBrokenUntil: [Int64: Int64] = [:]
    private var downloadingIds: Set<Int64> = []
    var nowMs: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    init(entries: [Int64: DownloadedEntry]) {
        self.entries = entries
    }

    func setEntries(_ newEntries: [Int64: DownloadedEntry]) {
        lock.lock()
        defer { lock.unlock() }
        entries = newEntries
    }

    func setDownloadingIds(_ ids: Set<Int64>) {
        lock.lock()
        defer { lock.unlock() }
        downloadingIds = ids
    }

    func invalidateReadability(songId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        readabilityCache.removeValue(forKey: songId)
    }

    func markLocalPlaybackError(songId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        localBrokenUntil[songId] = nowMs() + Self.localErrorCooldownMs
        readabilityCache.removeValue(forKey: songId)
    }

    func localFileURL(for songId: Int64) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        let now = nowMs()
        if let until = localBrokenUntil[songId], until > now {
            return nil
        }
        guard let entry = entries[songId], let url = entry.localFileURL else {
            return nil
        }
        let readable: Bool
        if let cached = readabilityCache[songId], now - cached.atMs < Self.readabilityCacheTTLMs {
            readable = cached.ok
        } else {
            readable = DownloadStorage.uriReadable(url)
            readabilityCache[songId] = (now, readable)
        }
        return readable ? url : nil
    }

    func localCoverURL(for songId: Int64) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[songId], let url = entry.localCoverURL else { return nil }
        return DownloadStorage.uriReadable(url) ? url : nil
    }

    func isDownloaded(songId: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries[songId] != nil
    }

    func isDownloading(songId: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return downloadingIds.contains(songId)
    }
}

@MainActor
@Observable
public final class DownloadManager {
    public private(set) var tasks: [DownloadTask] = []
    public private(set) var completed: [DownloadedEntry] = []
    public private(set) var settings: DownloadSettingsSnapshot

    private let client: NcmAPIClient
    private let resolver: DownloadUrlResolver
    private let baseDirectory: URL
    private let stagingDirectory: URL
    private let metadataDirectory: URL
    private let musicDirectoryOverride: URL?
    private let session: URLSession

    let box: LocalIndexBox

    private var entriesMap: [Int64: DownloadedEntry] = [:]
    private var tasksMap: [Int64: DownloadTask] = [:]
    private var taskOrder: [Int64] = []
    private var pausedIds: Set<Int64> = []
    private var removedIds: Set<Int64> = []

    private var workerTask: Task<Void, Never>?
    private var currentChildTask: Task<Void, Never>?
    private var currentSongId: Int64?
    private var workerGeneration: Int = 0

    private let indexFileURL: URL
    private let settingsFileURL: URL

    internal var retryDelayScale: Double = 1
    private static let maxNetworkRetries = 3
    private static let retryBaseDelayMs: Int64 = 2_000
    private static let retryMaxDelayMs: Int64 = 8_000

    private typealias ResolvedSuccess = (url: URL, ext: String, mime: String, level: String, br: Int64, size: Int64)

    public init(
        client: NcmAPIClient,
        baseDirectory: URL = AppPaths.defaultMusicDirectory,
        stagingDirectory: URL = AppPaths.cacheDirectory.appendingPathComponent("dl_staging", isDirectory: true),
        metadataDirectory: URL = AppPaths.supportDirectory,
        musicDirectoryOverride: URL? = nil,
        session: URLSession? = nil
    ) {
        self.client = client
        self.resolver = DownloadUrlResolver(client: client)
        self.baseDirectory = baseDirectory
        self.stagingDirectory = stagingDirectory
        self.metadataDirectory = metadataDirectory
        self.musicDirectoryOverride = musicDirectoryOverride
        self.indexFileURL = metadataDirectory.appendingPathComponent("offline_downloads.json")
        self.settingsFileURL = metadataDirectory.appendingPathComponent("offline_download_settings.json")

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.httpCookieStorage = nil
            config.httpCookieAcceptPolicy = .never
            config.urlCache = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 0
            self.session = URLSession(configuration: config)
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: metadataDirectory, withIntermediateDirectories: true)

        var loadedSettings = DownloadSettingsSnapshot(wifiOnly: false)
        if let data = try? Data(contentsOf: self.settingsFileURL),
           let decoded = try? JSONDecoder().decode(DownloadSettingsSnapshot.self, from: data) {
            loadedSettings = decoded
        }
        self.settings = loadedSettings

        var loadedEntries: [Int64: DownloadedEntry] = [:]
        if let data = try? Data(contentsOf: self.indexFileURL) {
            if let map = try? JSONDecoder().decode([String: DownloadedEntry].self, from: data) {
                for entry in map.values { loadedEntries[entry.song.id] = entry }
            } else if let list = try? JSONDecoder().decode([DownloadedEntry].self, from: data) {
                for entry in list { loadedEntries[entry.song.id] = entry }
            }
        }
        self.entriesMap = loadedEntries
        self.completed = loadedEntries.values.sorted { lhs, rhs in
            if lhs.downloadedAt != rhs.downloadedAt { return lhs.downloadedAt > rhs.downloadedAt }
            return lhs.song.id < rhs.song.id
        }
        self.box = LocalIndexBox(entries: loadedEntries)
    }

    // MARK: - Thread-safe local queries & playback hooks

    public nonisolated func localFileURL(for songId: Int64) -> URL? {
        box.localFileURL(for: songId)
    }

    public nonisolated func localCoverURL(for songId: Int64) -> URL? {
        box.localCoverURL(for: songId)
    }

    public nonisolated func markLocalPlaybackError(songId: Int64) {
        box.markLocalPlaybackError(songId: songId)
    }

    public nonisolated func markLocalTemporarilyBroken(songId: Int64) {
        box.markLocalPlaybackError(songId: songId)
    }

    public nonisolated func isDownloaded(songId: Int64) -> Bool {
        box.isDownloaded(songId: songId)
    }

    public nonisolated func isDownloading(songId: Int64) -> Bool {
        box.isDownloading(songId: songId)
    }

    // MARK: - Settings

    public func setQualityMode(_ mode: DownloadQualityMode) {
        settings.qualityMode = mode
        persistSettings()
    }

    public func setDirectoryURL(_ url: URL) {
        settings.directoryPath = url.isFileURL ? url.path : url.absoluteString
        persistSettings()
    }

    public func setWifiOnly(_ enabled: Bool) {
        settings.wifiOnly = enabled
        persistSettings()
    }

    // MARK: - Queue operations

    @discardableResult
    public func enqueue(song: Song) -> Bool {
        enqueue(songs: [song]) > 0
    }

    @discardableResult
    public func enqueue(songs: [Song]) -> Int {
        var added = 0
        for song in songs {
            guard song.id > 0 else { continue }
            if let existing = tasksMap[song.id], existing.status != .failed {
                continue
            }
            let alreadyInOrder = taskOrder.contains(song.id)
            tasksMap[song.id] = DownloadTask(song: DownloadSongSnapshot(song: song))
            if !alreadyInOrder { taskOrder.append(song.id) }
            pausedIds.remove(song.id)
            removedIds.remove(song.id)
            box.invalidateReadability(songId: song.id)
            added += 1
        }
        if added > 0 {
            emitTasks()
            startWorkerIfNeeded()
        }
        return added
    }

    public func pause(taskId: Int64) {
        pausedIds.insert(taskId)
        if currentSongId == taskId { currentChildTask?.cancel() }
        updateTask(taskId) { $0.status = .paused }
    }

    public func resume(taskId: Int64) {
        guard tasksMap[taskId] != nil else { return }
        pausedIds.remove(taskId)
        removedIds.remove(taskId)
        updateTask(taskId) { t in
            if t.status != .running { t.status = .queued }
            t.errorKind = nil
            t.errorDetail = nil
        }
        startWorkerIfNeeded()
    }

    public func cancel(taskId: Int64) {
        removedIds.insert(taskId)
        pausedIds.remove(taskId)
        if currentSongId == taskId { currentChildTask?.cancel() }
        tasksMap.removeValue(forKey: taskId)
        taskOrder.removeAll { $0 == taskId }
        emitTasks()
        deleteStagingParts(songId: taskId)
    }

    public func retry(taskId: Int64) {
        guard let task = tasksMap[taskId], task.status != .running else { return }
        pausedIds.remove(taskId)
        removedIds.remove(taskId)
        updateTask(taskId) { t in
            t.status = .queued
            t.errorKind = nil
            t.errorDetail = nil
        }
        startWorkerIfNeeded()
    }

    public func pauseAll() {
        let ids = tasksMap.values
            .filter { $0.status == .queued || $0.status == .waitingNetwork || $0.status == .running }
            .map(\.song.id)
        for id in ids {
            pause(taskId: id)
        }
    }

    public func resumeAll() {
        pausedIds.removeAll()
        let ids = tasksMap.values
            .filter { $0.status == .paused || $0.status == .failed }
            .map(\.song.id)
        for id in ids {
            removedIds.remove(id)
            updateTask(id) { t in
                t.status = .queued
                t.errorKind = nil
                t.errorDetail = nil
            }
        }
        if !ids.isEmpty { startWorkerIfNeeded() }
    }

    public func retryAllFailed() {
        let ids = tasksMap.values.filter { $0.status == .failed }.map(\.song.id)
        for id in ids {
            pausedIds.remove(id)
            removedIds.remove(id)
            updateTask(id) { t in
                t.status = .queued
                t.errorKind = nil
                t.errorDetail = nil
            }
        }
        if !ids.isEmpty { startWorkerIfNeeded() }
    }

    public func deleteDownloaded(songId: Int64) {
        guard let entry = entriesMap.removeValue(forKey: songId) else { return }
        box.invalidateReadability(songId: songId)
        if let fileURL = entry.localFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let coverURL = entry.localCoverURL {
            try? FileManager.default.removeItem(at: coverURL)
        }
        let standardCover = metadataDirectory
            .appendingPathComponent("covers", isDirectory: true)
            .appendingPathComponent("\(songId).jpg")
        try? FileManager.default.removeItem(at: standardCover)
        persistIndex()
        emitCompleted()
    }

    public func stopAllForAppTermination() {
        for task in tasksMap.values where task.status == .running || task.status == .waitingNetwork {
            pausedIds.insert(task.song.id)
            updateTask(task.song.id) { $0.status = .paused }
        }
        currentChildTask?.cancel()
        workerTask?.cancel()
        currentChildTask = nil
        workerTask = nil
        currentSongId = nil
        workerGeneration += 1
        emitTasks()
    }

    // MARK: - State helpers (MainActor)

    private var effectiveMusicDirectory: URL {
        if let path = settings.directoryPath, !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        if let override = musicDirectoryOverride {
            return override
        }
        return baseDirectory
    }

    private func snapshotTasks() -> [DownloadTask] {
        var ordered: [DownloadTask] = []
        var seen: Set<Int64> = []
        for id in taskOrder {
            if let task = tasksMap[id] {
                ordered.append(task)
                seen.insert(id)
            }
        }
        for (id, task) in tasksMap where !seen.contains(id) {
            ordered.append(task)
        }
        return ordered
    }

    private func emitTasks() {
        tasks = snapshotTasks()
        let activeIds = Set(
            tasks.filter { $0.status == .queued || $0.status == .running || $0.status == .waitingNetwork }.map(\.id)
        )
        box.setDownloadingIds(activeIds)
    }

    private func emitCompleted() {
        completed = entriesMap.values.sorted { lhs, rhs in
            if lhs.downloadedAt != rhs.downloadedAt { return lhs.downloadedAt > rhs.downloadedAt }
            return lhs.song.id < rhs.song.id
        }
        box.setEntries(entriesMap)
    }

    private func updateTask(_ id: Int64, transform: (inout DownloadTask) -> Void) {
        guard var current = tasksMap[id] else { return }
        transform(&current)
        tasksMap[id] = current
        emitTasks()
    }

    private func canContinue(songId: Int64) -> Bool {
        tasksMap[songId] != nil && !removedIds.contains(songId) && !pausedIds.contains(songId) && !Task.isCancelled
    }

    private func handleCancelled(songId: Int64) {
        guard let task = tasksMap[songId], !removedIds.contains(songId) else {
            if removedIds.contains(songId) {
                deleteStagingParts(songId: songId)
            }
            return
        }
        if pausedIds.contains(songId) || task.status == .running {
            updateTask(songId) { $0.status = .paused }
        }
    }

    private func persistIndex() {
        let dict = Dictionary(uniqueKeysWithValues: entriesMap.map { (String($0.key), $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(dict) else { return }
        try? data.write(to: indexFileURL, options: .atomic)
    }

    private func persistSettings() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: settingsFileURL, options: .atomic)
    }

    private func deleteStagingParts(songId: Int64) {
        let fm = FileManager.default
        let prefix = "\(songId)_"
        for name in (try? fm.contentsOfDirectory(atPath: stagingDirectory.path)) ?? [] where name.hasPrefix(prefix) {
            try? fm.removeItem(at: stagingDirectory.appendingPathComponent(name))
        }
    }

    private func cleanOtherExtParts(songId: Int64, keepExt: String) {
        let fm = FileManager.default
        let prefix = "\(songId)_"
        let keepName = "\(songId)_\(keepExt).part"
        for name in (try? fm.contentsOfDirectory(atPath: stagingDirectory.path)) ?? []
        where name.hasPrefix(prefix) && name != keepName {
            try? fm.removeItem(at: stagingDirectory.appendingPathComponent(name))
        }
    }

    // MARK: - Worker

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerGeneration += 1
        let gen = workerGeneration
        workerTask = Task { [weak self] in
            guard let self else { return }
            await self.runWorkerLoop(generation: gen)
        }
    }

    private func runWorkerLoop(generation gen: Int) async {
        defer {
            if self.workerGeneration == gen {
                self.workerTask = nil
                self.currentChildTask = nil
                self.currentSongId = nil
            }
        }
        while !Task.isCancelled {
            guard let next = snapshotTasks().first(where: {
                $0.status == .queued && !pausedIds.contains($0.id) && !removedIds.contains($0.id)
            }) else {
                break
            }
            let songId = next.id
            let child = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.executeTask(songId: songId)
            }
            currentChildTask = child
            currentSongId = songId
            await child.value
            if self.workerGeneration == gen {
                currentChildTask = nil
                currentSongId = nil
            }
        }
    }

    private func sleepRetryBackoff(attempt: Int) async {
        let ms = min(Self.retryBaseDelayMs * Int64(attempt), Self.retryMaxDelayMs)
        let scaledNs = Double(ms) * 1_000_000.0 * retryDelayScale
        guard scaledNs > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(scaledNs))
    }

    private func executeTask(songId: Int64) async {
        guard let initial = tasksMap[songId], initial.status == .queued else { return }
        if pausedIds.contains(songId) || removedIds.contains(songId) {
            handleCancelled(songId: songId)
            return
        }

        let mode = settings.qualityMode
        var verifiedPart: URL?
        var resolvedInfo: ResolvedSuccess?
        var attempt = 0

        taskLoop: while !Task.isCancelled {
            let privilege: SongPrivilege? = (initial.song.privilegeFee != nil || initial.song.privilegeSt != nil)
                ? SongPrivilege(st: initial.song.privilegeSt, fee: initial.song.privilegeFee)
                : nil
            let resolved = await resolver.resolve(songId: songId, privilege: privilege, mode: mode)

            switch resolved {
            case .failure(let kind, let detail):
                if kind == .network && attempt < Self.maxNetworkRetries && canContinue(songId: songId) {
                    attempt += 1
                    await sleepRetryBackoff(attempt: attempt)
                    continue
                }
                if !canContinue(songId: songId) {
                    handleCancelled(songId: songId)
                } else {
                    updateTask(songId) { t in
                        t.status = .failed
                        t.errorKind = kind
                        t.errorDetail = detail.map { String($0.prefix(120)) }
                    }
                }
                return

            case .success(let url, let ext, let mime, let level, let br, let size):
                if !canContinue(songId: songId) {
                    handleCancelled(songId: songId)
                    return
                }
                cleanOtherExtParts(songId: songId, keepExt: ext)
                let part = stagingDirectory.appendingPathComponent("\(songId)_\(ext).part")
                let info: ResolvedSuccess = (url, ext, mime, level, br, size)
                updateTask(songId) { t in
                    t.status = .running
                    t.errorKind = nil
                    t.errorDetail = nil
                }

                do {
                    try await downloadHttpToPart(info: info, part: part, songId: songId)
                    try Task.checkCancellation()
                    if !canContinue(songId: songId) {
                        handleCancelled(songId: songId)
                        return
                    }
                    try await verifyPartFile(
                        part: part,
                        infoExt: ext,
                        infoSize: size,
                        songId: songId,
                        mode: mode,
                        expectedDurationMs: initial.song.durationMs
                    )
                    verifiedPart = part
                    resolvedInfo = info
                    break taskLoop
                } catch let failure as DownloadFailure {
                    if failure.kind == .network && attempt < Self.maxNetworkRetries && canContinue(songId: songId) {
                        attempt += 1
                        await sleepRetryBackoff(attempt: attempt)
                        continue
                    }
                    if !canContinue(songId: songId) {
                        handleCancelled(songId: songId)
                    } else {
                        updateTask(songId) { t in
                            t.status = .failed
                            t.errorKind = failure.kind
                            t.errorDetail = failure.detail.map { String($0.prefix(120)) }
                        }
                    }
                    return
                } catch is CancellationError {
                    handleCancelled(songId: songId)
                    return
                } catch let urlError as URLError where urlError.code == .cancelled {
                    handleCancelled(songId: songId)
                    return
                } catch {
                    if !canContinue(songId: songId) {
                        handleCancelled(songId: songId)
                        return
                    }
                    if attempt < Self.maxNetworkRetries {
                        attempt += 1
                        await sleepRetryBackoff(attempt: attempt)
                        continue
                    }
                    updateTask(songId) { t in
                        t.status = .failed
                        t.errorKind = .network
                        t.errorDetail = String(error.localizedDescription.prefix(120))
                    }
                    return
                }
            }
        }

        guard let part = verifiedPart, let info = resolvedInfo, canContinue(songId: songId) else {
            handleCancelled(songId: songId)
            return
        }

        let targetDir = effectiveMusicDirectory
        let targetTreePath = targetDir.path
        let desiredName = DownloadFormatVerifier.baseFileName(artist: initial.song.artist, title: initial.song.name, ext: info.ext)
        let previousCover = entriesMap[songId]?.localCoverUri
        let otherEntries = entriesMap.values.filter { $0.song.id != songId }

        let committed: (url: URL, fileName: String, sizeBytes: Int64)
        do {
            committed = try DownloadStorage.writeToTarget(
                partFile: part,
                desiredName: desiredName,
                ext: info.ext,
                songId: songId,
                targetDir: targetDir,
                targetTreePath: targetTreePath,
                existingSameSongEntry: entriesMap[songId],
                otherEntries: otherEntries
            )
        } catch {
            if !canContinue(songId: songId) {
                handleCancelled(songId: songId)
            } else {
                let kind = Self.isStorageUnavailableError(error) ? DownloadErrorKind.storageUnavailable : DownloadErrorKind.writeFailed
                updateTask(songId) { t in
                    t.status = .failed
                    t.errorKind = kind
                    t.errorDetail = String(error.localizedDescription.prefix(120))
                }
            }
            return
        }

        if !canContinue(songId: songId) {
            handleCancelled(songId: songId)
            return
        }

        let coverLocal = await downloadCoverBestEffort(songId: songId, coverUrl: initial.song.coverUrl)
        let entry = DownloadedEntry(
            song: initial.song,
            uri: committed.url.absoluteString,
            fileName: committed.fileName,
            ext: info.ext,
            level: info.level,
            br: info.br,
            sizeBytes: committed.sizeBytes,
            tree: targetTreePath,
            localCoverUri: coverLocal ?? previousCover,
            downloadedAt: Int64(Date().timeIntervalSince1970 * 1000)
        )
        entriesMap[songId] = entry
        box.invalidateReadability(songId: songId)
        persistIndex()
        emitCompleted()
        try? FileManager.default.removeItem(at: part)
        tasksMap.removeValue(forKey: songId)
        taskOrder.removeAll { $0 == songId }
        pausedIds.remove(songId)
        removedIds.remove(songId)
        emitTasks()
    }

    private nonisolated static func isStorageUnavailableError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            return ns.code == NSFileWriteNoPermissionError
                || ns.code == NSFileWriteVolumeReadOnlyError
                || ns.code == NSFileNoSuchFileError
        }
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(EROFS) || ns.code == Int(EACCES) || ns.code == Int(EPERM)
        }
        return false
    }

    @MainActor
    private func updateProgress(songId: Int64, downloaded: Int64, total: Int64) {
        let pct = total > 0 ? min(1.0, max(0.0, Double(downloaded) / Double(total))) : 0
        updateTask(songId) { t in
            if t.status != .paused { t.status = .running }
            t.progress = pct
            t.downloadedBytes = downloaded
            t.totalBytes = total
        }
    }

    // MARK: - Transfer, verify, cover (off MainActor)

    private nonisolated func downloadHttpToPart(info: ResolvedSuccess, part: URL, songId: Int64) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        var existing = DownloadStorage.fileSize(of: part)
        if existing > 0, info.size > 0, existing == info.size {
            await updateProgress(songId: songId, downloaded: existing, total: info.size)
            return
        }
        if existing > 0, info.size > 0, existing > info.size {
            try? fm.removeItem(at: part)
            existing = 0
        }

        var request = URLRequest(url: info.url, timeoutInterval: 30)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        if existing > 0 {
            request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range")
        }

        do {
            let (asyncBytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DownloadFailure(kind: .network, detail: "non-HTTP response")
            }
            guard (200..<300).contains(http.statusCode) else {
                throw DownloadFailure(kind: .network, detail: "HTTP \(http.statusCode)")
            }
            try Task.checkCancellation()

            let append = existing > 0 && http.statusCode == 206
            if !append {
                existing = 0
                if fm.fileExists(atPath: part.path) {
                    try fm.removeItem(at: part)
                }
                guard fm.createFile(atPath: part.path, contents: nil) else {
                    throw DownloadFailure(kind: .writeFailed, detail: "create staging file failed")
                }
            }

            let total: Int64
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let slashIndex = contentRange.lastIndex(of: "/") {
                let afterSlash = contentRange[contentRange.index(after: slashIndex)...]
                    .trimmingCharacters(in: .whitespaces)
                let fallbackLen = http.expectedContentLength >= 0 ? http.expectedContentLength : 0
                total = Int64(afterSlash) ?? (existing + fallbackLen)
            } else if http.expectedContentLength >= 0 {
                total = existing + http.expectedContentLength
            } else {
                total = info.size
            }

            await updateProgress(songId: songId, downloaded: existing, total: total)

            do {
                let handle = try FileHandle(forWritingTo: part)
                defer { try? handle.close() }
                if append {
                    try handle.seekToEnd()
                }

                var buffer = Data()
                buffer.reserveCapacity(65_536)
                var writtenNow = existing
                var lastEmit = Date.distantPast

                for try await byte in asyncBytes {
                    if Task.isCancelled { throw CancellationError() }
                    buffer.append(byte)
                    if buffer.count >= 65_536 {
                        try handle.write(contentsOf: buffer)
                        writtenNow += Int64(buffer.count)
                        buffer.removeAll(keepingCapacity: true)
                        let now = Date()
                        if now.timeIntervalSince(lastEmit) >= 0.22 {
                            lastEmit = now
                            await updateProgress(songId: songId, downloaded: writtenNow, total: total)
                        }
                    }
                }
                if !buffer.isEmpty {
                    try handle.write(contentsOf: buffer)
                    writtenNow += Int64(buffer.count)
                    buffer.removeAll(keepingCapacity: false)
                }
                try handle.synchronize()
                await updateProgress(songId: songId, downloaded: writtenNow, total: max(total, writtenNow))
            }

            let finalLen = DownloadStorage.fileSize(of: part)
            if finalLen <= 0 {
                throw DownloadFailure(kind: .incomplete, detail: "empty file")
            }
        } catch let failure as DownloadFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw urlError
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw DownloadFailure(kind: .network, detail: "\(type(of: error)): \(error.localizedDescription)")
        }
    }

    private nonisolated func verifyPartFile(
        part: URL,
        infoExt: String,
        infoSize: Int64,
        songId: Int64,
        mode: DownloadQualityMode,
        expectedDurationMs: Int64?
    ) async throws {
        let fm = FileManager.default
        let partLen = DownloadStorage.fileSize(of: part)
        if partLen <= 0 {
            throw DownloadFailure(kind: .incomplete, detail: "empty part")
        }

        var head = Data()
        if let handle = try? FileHandle(forReadingFrom: part) {
            head = (try? handle.read(upToCount: 16)) ?? Data()
            try? handle.close()
        }

        if DownloadFormatVerifier.isNcmHeader(head) {
            try? fm.removeItem(at: part)
            throw DownloadFailure(kind: .ncmForbidden, detail: "ncm magic")
        }
        guard let detected = DownloadFormatVerifier.detectAudioExt(head) else {
            try? fm.removeItem(at: part)
            throw DownloadFailure(kind: .badFormat, detail: "unrecognized audio header")
        }
        if mode == .losslessOnly && infoExt != "flac" {
            throw DownloadFailure(kind: .qualityUnavailable, detail: "lossless only requires flac")
        }
        let headBytes = [UInt8](head)
        if detected != infoExt || (infoExt == "flac" && (headBytes.count < 4 || headBytes[3] != 0x43)) {
            try? fm.removeItem(at: part)
            throw DownloadFailure(kind: .badFormat, detail: "detected=\(detected) expected=\(infoExt)")
        }

        if infoSize > 0 && partLen != infoSize {
            if partLen > infoSize { try? fm.removeItem(at: part) }
            throw DownloadFailure(kind: .incomplete, detail: "size \(partLen) != \(infoSize)")
        }

        try Task.checkCancellation()

        let probeURL = stagingDirectory.appendingPathComponent("\(songId)_probe_\(UUID().uuidString).\(infoExt)")
        do {
            do {
                try fm.linkItem(at: part, to: probeURL)
            } catch {
                try fm.copyItem(at: part, to: probeURL)
            }
        } catch {
            throw DownloadFailure(kind: .badFormat, detail: "probe link failed: \(error.localizedDescription)")
        }
        defer { try? fm.removeItem(at: probeURL) }

        let asset = AVURLAsset(url: probeURL)
        let duration: CMTime
        do {
            duration = try await asset.load(.duration)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw DownloadFailure(kind: .badFormat, detail: "metadata read failed: \(error.localizedDescription)")
        }
        try Task.checkCancellation()

        let seconds = CMTimeGetSeconds(duration)
        if seconds.isFinite {
            let durMs = Int64((seconds * 1000.0).rounded())
            if durMs < 10_000 {
                try? fm.removeItem(at: part)
                throw DownloadFailure(kind: .incomplete, detail: "duration too short \(durMs)")
            }
            if let expected = expectedDurationMs, expected >= 60_000, Double(durMs) < Double(expected) * 0.7 {
                try? fm.removeItem(at: part)
                throw DownloadFailure(kind: .trialOnly, detail: "dur \(durMs) << \(expected)")
            }
        }
    }

    private nonisolated func downloadCoverBestEffort(songId: Int64, coverUrl: String?) async -> String? {
        guard let coverUrl, !coverUrl.isEmpty, coverUrl.hasPrefix("http") else { return nil }
        let target = CoverUrls.small(coverUrl) ?? coverUrl
        guard let url = URL(string: target) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return nil }
            let coversDir = metadataDirectory.appendingPathComponent("covers", isDirectory: true)
            try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
            let fileURL = coversDir.appendingPathComponent("\(songId).jpg")
            try data.write(to: fileURL, options: .atomic)
            return DownloadStorage.fileSize(of: fileURL) > 0 ? fileURL.absoluteString : nil
        } catch {
            return nil
        }
    }
}
