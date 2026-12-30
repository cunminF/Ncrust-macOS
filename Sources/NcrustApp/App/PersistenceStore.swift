import Foundation
import NcrustCore
import NcrustNetwork

/// 播放会话落盘信封（显式键名，对齐 PlaybackStateManager 的原子保存思路）。
public struct SavedPlaybackSession: Codable, Equatable {
    public var queue: [Song]
    public var currentIndex: Int
    public var mode: QueueMode
    public var fmMode: Bool
    public var shuffledIndices: [Int]
    public var shuffledPosition: Int
    public var positionMs: Int64

    public init(queue: [Song], currentIndex: Int, mode: QueueMode, fmMode: Bool, shuffledIndices: [Int], shuffledPosition: Int, positionMs: Int64) {
        self.queue = queue
        self.currentIndex = currentIndex
        self.mode = mode
        self.fmMode = fmMode
        self.shuffledIndices = shuffledIndices
        self.shuffledPosition = shuffledPosition
        self.positionMs = positionMs
    }
}

public struct SearchHistoryEntry: Codable, Equatable {
    public var query: String
    public var timestampMs: Int64
}

public final class AppPersistence {
    public let directory: URL
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        self.directory = directory ?? AppPaths.supportDirectory
        AppPaths.ensureDirectory(self.directory, mode: 0o700)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
    }

    public func url(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName)
    }

    private func write<T: Encodable>(_ value: T, to fileName: String) {
        guard let data = try? encoder.encode(value) else { return }
        try? AppPaths.writePrivateData(data, to: url(for: fileName))
    }

    private func read<T: Decodable>(_ type: T.Type, from fileName: String) -> T? {
        guard let data = try? Data(contentsOf: url(for: fileName)) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    // MARK: - 歌词缓存（上限 200 首，对齐 LyricsCache）

    private var lyricsCacheOrder: [Int64] = []
    private var lyricsCacheMap: [Int64: [LrcLine]] = [:]
    private var lyricsLoaded = false

    public func cachedLyrics(songId: Int64) -> [LrcLine]? {
        loadLyricsCacheIfNeeded()
        return lyricsCacheMap[songId]
    }

    public func storeLyrics(songId: Int64, lines: [LrcLine]) {
        loadLyricsCacheIfNeeded()
        if lyricsCacheMap[songId] == nil {
            lyricsCacheOrder.append(songId)
        }
        lyricsCacheMap[songId] = lines
        while lyricsCacheOrder.count > 200 {
            let removed = lyricsCacheOrder.removeFirst()
            lyricsCacheMap.removeValue(forKey: removed)
        }
        write(LyricsCacheFile(order: lyricsCacheOrder, map: lyricsCacheMap), to: "lyrics_cache.json")
    }

    private struct LyricsCacheFile: Codable {
        var order: [Int64]
        var map: [Int64: [LrcLine]]
    }

    private func loadLyricsCacheIfNeeded() {
        guard !lyricsLoaded else { return }
        lyricsLoaded = true
        if let file: LyricsCacheFile = read(LyricsCacheFile.self, from: "lyrics_cache.json") {
            lyricsCacheOrder = file.order
            lyricsCacheMap = file.map
        }
    }

    // MARK: - 播放会话

    public func savePlaybackSession(_ session: SavedPlaybackSession) {
        write(session, to: "playback_session.json")
    }

    public func loadPlaybackSession() -> SavedPlaybackSession? {
        read(SavedPlaybackSession.self, from: "playback_session.json")
    }

    // MARK: - 搜索历史（≤10 条，14 天 TTL，对齐 search_history）

    public func loadSearchHistory() -> [String] {
        let cutoff = Int64(Date().timeIntervalSince1970 * 1000) - 14 * 24 * 60 * 60 * 1000
        let entries = read([SearchHistoryEntry].self, from: "search_history.json") ?? []
        return entries.filter { $0.timestampMs >= cutoff }.prefix(10).map(\.query)
    }

    public func addSearchHistory(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var entries = read([SearchHistoryEntry].self, from: "search_history.json") ?? []
        entries.removeAll { $0.query == trimmed }
        entries.insert(SearchHistoryEntry(query: trimmed, timestampMs: Int64(Date().timeIntervalSince1970 * 1000)), at: 0)
        if entries.count > 10 { entries = Array(entries.prefix(10)) }
        write(entries, to: "search_history.json")
    }

    public func clearSearchHistory() {
        write([SearchHistoryEntry](), to: "search_history.json")
    }

    // MARK: - 收藏缓存与待同步意图

    public func loadLikedIds() -> Set<Int64> {
        Set(read([Int64].self, from: "library_liked_ids.json") ?? [])
    }

    public func saveLikedIds(_ ids: Set<Int64>) {
        write(Array(ids).sorted(), to: "library_liked_ids.json")
    }

    public struct PendingLikesEnvelope: Codable, Equatable {
        public var ownerUid: Int64?
        public var items: [Int64: Bool]

        public init(ownerUid: Int64?, items: [Int64: Bool]) {
            self.ownerUid = ownerUid
            self.items = items
        }
    }

    /// 带属主账号的 pending 信封；兼容读取旧版裸 [Int64: Bool] 字典。
    public func loadPendingLikes() -> (ownerUid: Int64?, items: [Int64: Bool]) {
        if let envelope = read(PendingLikesEnvelope.self, from: "pending_likes.json") {
            return (envelope.ownerUid, envelope.items)
        }
        return (nil, read([Int64: Bool].self, from: "pending_likes.json") ?? [:])
    }

    public func savePendingLikes(_ pending: [Int64: Bool], ownerUid: Int64?) {
        write(PendingLikesEnvelope(ownerUid: ownerUid, items: pending), to: "pending_likes.json")
    }

    public func loadCachedProfile() -> UserProfileInfo? {
        read(UserProfileInfo.self, from: "cached_profile.json")
    }

    public func saveCachedProfile(_ profile: UserProfileInfo?) {
        if let profile {
            write(profile, to: "cached_profile.json")
        } else {
            try? FileManager.default.removeItem(at: url(for: "cached_profile.json"))
        }
    }
}

// MARK: - LrcLine Codable 扩展（供歌词磁盘缓存使用）

extension LrcLine: Codable {
    enum CodingKeys: String, CodingKey { case timeMs, text, translation }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            timeMs: try c.decode(Int64.self, forKey: .timeMs),
            text: try c.decode(String.self, forKey: .text),
            translation: try c.decodeIfPresent(String.self, forKey: .translation) ?? ""
        )
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(timeMs, forKey: .timeMs)
        try c.encode(text, forKey: .text)
        try c.encode(translation, forKey: .translation)
    }
}
