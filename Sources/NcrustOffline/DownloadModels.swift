import Foundation
import NcrustCore

public enum DownloadQualityMode: String, Codable, CaseIterable {
    case losslessFirst = "lossless_first"
    case losslessOnly = "lossless_only"
    case mp3First = "mp3_first"

    public var ladder: [String] {
        switch self {
        case .losslessFirst: return ["lossless", "exhigh", "higher", "standard"]
        case .losslessOnly: return ["lossless"]
        case .mp3First: return ["exhigh", "higher", "standard"]
        }
    }

    public static func fromWire(_ value: String?) -> DownloadQualityMode {
        guard let value else { return .losslessFirst }
        return DownloadQualityMode(rawValue: value) ?? .losslessFirst
    }

    public var displayName: String {
        switch self {
        case .losslessFirst: return "优先无损 FLAC"
        case .losslessOnly: return "仅无损 FLAC（不接受 MP3）"
        case .mp3First: return "优先 320K MP3"
        }
    }
}

public enum DownloadTaskStatus: String, Codable {
    case queued = "QUEUED"
    case running = "RUNNING"
    case paused = "PAUSED"
    case waitingNetwork = "WAITING_WIFI"
    case failed = "FAILED"
}

public enum DownloadErrorKind: String, Codable {
    case trialOnly = "TRIAL_ONLY"
    case qualityUnavailable = "QUALITY_UNAVAILABLE"
    case containerUnsupported = "CONTAINER_UNSUPPORTED"
    case network = "NETWORK"
    case incomplete = "INCOMPLETE"
    case badFormat = "BAD_FORMAT"
    case ncmForbidden = "NCM_FORBIDDEN"
    case writeFailed = "WRITE_FAILED"
    case storageUnavailable = "STORAGE_UNAVAILABLE"

    public var displayText: String {
        switch self {
        case .trialOnly: return "仅可试听（非完整曲目）"
        case .qualityUnavailable: return "当前音质档位不可用"
        case .containerUnsupported: return "不支持的音频容器"
        case .network: return "网络错误（可重试续传）"
        case .incomplete: return "文件不完整（试听片段或时长不足）"
        case .badFormat: return "文件格式无效"
        case .ncmForbidden: return "拒绝加密 NCM 格式"
        case .writeFailed: return "写入磁盘失败"
        case .storageUnavailable: return "存储目录不可用"
        }
    }
}

public struct DownloadSongSnapshot: Equatable, Codable {
    public var id: Int64
    public var name: String
    public var artist: String
    public var albumName: String
    public var coverUrl: String?
    public var durationMs: Int64?
    public var privilegeFee: Int?
    public var privilegeSt: Int?

    public init(id: Int64, name: String, artist: String, albumName: String, coverUrl: String?, durationMs: Int64?, privilegeFee: Int?, privilegeSt: Int?) {
        self.id = id
        self.name = name
        self.artist = artist
        self.albumName = albumName
        self.coverUrl = coverUrl
        self.durationMs = durationMs
        self.privilegeFee = privilegeFee
        self.privilegeSt = privilegeSt
    }

    public init(song: Song) {
        self.id = song.id
        self.name = song.name
        self.artist = (song.artists ?? []).map(\.name).joined(separator: "/")
        self.albumName = song.album?.name ?? ""
        if let url = song.album?.picUrl, url.hasPrefix("http") {
            self.coverUrl = url
        } else {
            self.coverUrl = nil
        }
        self.durationMs = song.durationMs > 0 ? song.durationMs : nil
        self.privilegeFee = song.privilege?.fee
        self.privilegeSt = song.privilege?.st
    }

    enum CodingKeys: String, CodingKey {
        case id, name, artist, album, cover, dur, fee, st
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int64.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
        albumName = try c.decodeIfPresent(String.self, forKey: .album) ?? ""
        coverUrl = try c.decodeIfPresent(String.self, forKey: .cover)
        if coverUrl?.isEmpty == true { coverUrl = nil }
        durationMs = try c.decodeIfPresent(Int64.self, forKey: .dur)
        privilegeFee = try c.decodeIfPresent(Int.self, forKey: .fee)
        privilegeSt = try c.decodeIfPresent(Int.self, forKey: .st)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(artist, forKey: .artist)
        try c.encode(albumName, forKey: .album)
        try c.encode(coverUrl, forKey: .cover)
        try c.encode(durationMs, forKey: .dur)
        try c.encode(privilegeFee, forKey: .fee)
        try c.encode(privilegeSt, forKey: .st)
    }

    public func toSong() -> Song {
        Song(
            id: id,
            name: name,
            artists: artist.isEmpty ? nil : [ArtistItem(name: artist)],
            album: AlbumItem(id: nil, name: albumName, picUrl: coverUrl),
            durationMs: durationMs ?? 0
        )
    }
}

public struct DownloadTask: Equatable, Identifiable {
    public var id: Int64 { song.id }
    public var song: DownloadSongSnapshot
    public var status: DownloadTaskStatus
    public var progress: Double
    public var downloadedBytes: Int64
    public var totalBytes: Int64
    public var errorKind: DownloadErrorKind?
    public var errorDetail: String?

    public init(
        song: DownloadSongSnapshot,
        status: DownloadTaskStatus = .queued,
        progress: Double = 0,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        errorKind: DownloadErrorKind? = nil,
        errorDetail: String? = nil
    ) {
        self.song = song
        self.status = status
        self.progress = progress
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.errorKind = errorKind
        self.errorDetail = errorDetail
    }
}

public struct DownloadedEntry: Equatable, Codable, Identifiable {
    public var id: Int64 { song.id }
    public var song: DownloadSongSnapshot
    public var uri: String
    public var fileName: String
    public var ext: String
    public var level: String
    public var br: Int64
    public var sizeBytes: Int64
    public var tree: String?
    public var localCoverUri: String?
    public var downloadedAt: Int64

    public init(
        song: DownloadSongSnapshot,
        uri: String,
        fileName: String,
        ext: String,
        level: String,
        br: Int64,
        sizeBytes: Int64,
        tree: String? = nil,
        localCoverUri: String? = nil,
        downloadedAt: Int64
    ) {
        self.song = song
        self.uri = uri
        self.fileName = fileName
        self.ext = ext
        self.level = level
        self.br = br
        self.sizeBytes = sizeBytes
        self.tree = tree
        self.localCoverUri = localCoverUri
        self.downloadedAt = downloadedAt
    }

    enum CodingKeys: String, CodingKey {
        case song, uri, fileName, ext, level, br, size, tree, coverLocal, at
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        song = try c.decode(DownloadSongSnapshot.self, forKey: .song)
        uri = try c.decode(String.self, forKey: .uri)
        fileName = try c.decode(String.self, forKey: .fileName)
        ext = try c.decode(String.self, forKey: .ext)
        level = try c.decodeIfPresent(String.self, forKey: .level) ?? "lossless"
        br = try c.decodeIfPresent(Int64.self, forKey: .br) ?? 0
        sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0
        tree = try c.decodeIfPresent(String.self, forKey: .tree)
        if tree?.isEmpty == true { tree = nil }
        localCoverUri = try c.decodeIfPresent(String.self, forKey: .coverLocal)
        if localCoverUri?.isEmpty == true { localCoverUri = nil }
        downloadedAt = try c.decodeIfPresent(Int64.self, forKey: .at) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(song, forKey: .song)
        try c.encode(uri, forKey: .uri)
        try c.encode(fileName, forKey: .fileName)
        try c.encode(ext, forKey: .ext)
        try c.encode(level, forKey: .level)
        try c.encode(br, forKey: .br)
        try c.encode(sizeBytes, forKey: .size)
        try c.encode(tree, forKey: .tree)
        try c.encode(localCoverUri, forKey: .coverLocal)
        try c.encode(downloadedAt, forKey: .at)
    }

    public var localFileURL: URL? {
        if uri.hasPrefix("file://") { return URL(string: uri) }
        if uri.hasPrefix("/") { return URL(fileURLWithPath: uri) }
        return nil
    }

    public var localCoverURL: URL? {
        guard let localCoverUri else { return nil }
        if localCoverUri.hasPrefix("file://") { return URL(string: localCoverUri) }
        if localCoverUri.hasPrefix("/") { return URL(fileURLWithPath: localCoverUri) }
        return nil
    }

    /// 对齐 Android `toSongItem()`：本地下载封面优先作为 album.picUrl。
    public func toSong() -> Song {
        Song(
            id: song.id,
            name: song.name,
            artists: song.artist.isEmpty ? nil : [ArtistItem(name: song.artist)],
            album: AlbumItem(id: nil, name: song.albumName, picUrl: localCoverUri ?? song.coverUrl),
            durationMs: song.durationMs ?? 0
        )
    }
}

public struct DownloadSettingsSnapshot: Equatable, Codable {
    public var directoryPath: String?
    public var qualityMode: DownloadQualityMode
    public var wifiOnly: Bool

    public init(directoryPath: String? = nil, qualityMode: DownloadQualityMode = .losslessFirst, wifiOnly: Bool = false) {
        self.directoryPath = directoryPath
        self.qualityMode = qualityMode
        self.wifiOnly = wifiOnly
    }

    enum CodingKeys: String, CodingKey {
        case directoryPath, qualityMode, wifiOnly
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        directoryPath = try c.decodeIfPresent(String.self, forKey: .directoryPath)
        if directoryPath?.isEmpty == true { directoryPath = nil }
        qualityMode = (try? c.decode(DownloadQualityMode.self, forKey: .qualityMode)) ?? .losslessFirst
        wifiOnly = (try? c.decode(Bool.self, forKey: .wifiOnly)) ?? false
    }
}

public enum DownloadFormatVerifier {
    public static func isNcmHeader(_ head: Data) -> Bool {
        let bytes = [UInt8](head.prefix(4))
        guard bytes.count >= 4 else { return false }
        return bytes[0] == 0x43 && bytes[1] == 0x54 && bytes[2] == 0x45 && bytes[3] == 0x4E
    }

    public static func detectAudioExt(_ head: Data) -> String? {
        let b = [UInt8](head.prefix(16))
        guard b.count >= 3, !isNcmHeader(head) else { return nil }
        if b[0] == 0x66, b[1] == 0x4C, b[2] == 0x61, (b.count < 4 || b[3] == 0x43) {
            return "flac"
        }
        if b[0] == 0x49, b[1] == 0x44, b[2] == 0x33 {
            return "mp3"
        }
        if b[0] == 0xFF, (Int(b[1]) & 0xE0) == 0xE0 {
            return "mp3"
        }
        return nil
    }

    public static func expectedExtForType(_ type: String?) -> String? {
        guard let lower = type?.lowercased() else { return nil }
        if lower == "flac" { return "flac" }
        if lower == "mp3" { return "mp3" }
        return nil
    }

    public static func sanitizeComponent(_ raw: String, maxChars: Int = 90) -> String {
        var cleaned = String()
        for scalar in raw.unicodeScalars {
            if scalar.value >= 32, !"/\\:*?\"<>|".unicodeScalars.contains(scalar) {
                cleaned.unicodeScalars.append(scalar)
            } else {
                cleaned.append(" ")
            }
        }
        let collapsed = cleaned.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[. ]+$"#, with: "", options: .regularExpression)
        let cut = collapsed.count > maxChars ? String(collapsed.prefix(maxChars)).trimmingCharacters(in: .whitespaces) : collapsed
        return cut.isEmpty ? "song" : cut
    }

    public static func baseFileName(artist: String, title: String, ext: String, maxBaseChars: Int = 110) -> String {
        let rawBase = artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : "\(artist) - \(title)"
        return "\(sanitizeComponent(rawBase, maxChars: maxBaseChars)).\(ext)"
    }

    public static func resolveNonConflictingName(candidate: String, ext: String, songId: Int64, usedNamesLower: Set<String>) -> String {
        if !usedNamesLower.contains(candidate.lowercased()) { return candidate }
        let suffix = ".\(ext)"
        let base = candidate.hasSuffix(suffix) ? String(candidate.dropLast(suffix.count)) : candidate
        return "\(base)_\(songId)\(suffix)"
    }

    public static func formatTreeDocumentId(_ docId: String, internalLabel: String, sdLabel: String) -> String {
        if docId.hasPrefix("primary:") {
            let rest = String(docId.dropFirst("primary:".count)).replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
            return "\(internalLabel)/\(rest)"
        }
        if docId.contains(":") {
            let parts = docId.split(separator: ":", maxSplits: 1).map(String.init)
            let tail = parts.count > 1 && !parts[1].isEmpty ? "/\(parts[1])" : ""
            return "\(sdLabel)(\(parts[0]))\(tail)"
        }
        return docId
    }
}
