import Foundation

public struct ArtistItem: Equatable, Codable, Hashable, Sendable {
    public var id: Int64?
    public var name: String

    public init(id: Int64? = nil, name: String) {
        self.id = id
        self.name = name
    }
}

public struct AlbumItem: Equatable, Codable, Hashable, Sendable {
    public var id: Int64?
    public var name: String?
    public var picUrl: String?

    public init(id: Int64? = nil, name: String? = nil, picUrl: String? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
    }
}

public struct SongPrivilege: Equatable, Codable, Hashable, Sendable {
    public var st: Int?
    public var pl: Int64?
    public var fee: Int?

    public init(st: Int? = nil, pl: Int64? = nil, fee: Int? = nil) {
        self.st = st
        self.pl = pl
        self.fee = fee
    }
}

/// 对齐 Android `network/SongItem`（去掉 Compose 注解，纯值类型）。
public struct Song: Equatable, Codable, Hashable, Sendable, Identifiable {
    public var id: Int64
    public var name: String
    public var artists: [ArtistItem]?
    public var album: AlbumItem?
    public var durationMs: Int64
    public var privilege: SongPrivilege?
    public var trackNumber: Int?

    public init(
        id: Int64,
        name: String,
        artists: [ArtistItem]? = nil,
        album: AlbumItem? = nil,
        durationMs: Int64 = 0,
        privilege: SongPrivilege? = nil,
        trackNumber: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.artists = artists
        self.album = album
        self.durationMs = durationMs
        self.privilege = privilege
        self.trackNumber = trackNumber
    }

    public var artistsText: String {
        (artists ?? []).map(\.name).joined(separator: " / ")
    }

    public var coverUrl: String? { album?.picUrl }
}

public struct PlaylistSummary: Equatable, Codable, Hashable, Sendable, Identifiable {
    public var id: Int64
    public var name: String
    public var coverUrl: String
    public var trackCount: Int
    public var creatorName: String?
    public var creatorUserId: Int64
    public var specialType: Int
    public var privacy: Int
    public var subscribed: Bool
    public var playCount: Int64
    public var description: String

    public init(
        id: Int64,
        name: String,
        coverUrl: String = "",
        trackCount: Int = 0,
        creatorName: String? = nil,
        creatorUserId: Int64 = 0,
        specialType: Int = 0,
        privacy: Int = 0,
        subscribed: Bool = false,
        playCount: Int64 = 0,
        description: String = ""
    ) {
        self.id = id
        self.name = name
        self.coverUrl = coverUrl
        self.trackCount = trackCount
        self.creatorName = creatorName
        self.creatorUserId = creatorUserId
        self.specialType = specialType
        self.privacy = privacy
        self.subscribed = subscribed
        self.playCount = playCount
        self.description = description
    }

    public func isOwnedBy(userId: Int64) -> Bool {
        userId > 0 && id > 0 && specialType == 0 && !subscribed && creatorUserId == userId
    }

    public var isLikedPlaylist: Bool {
        specialType == 5 || name.contains("我喜欢的音乐")
    }
}

public struct AlbumSummary: Equatable, Codable, Hashable, Sendable, Identifiable {
    public var id: Int64
    public var name: String
    public var picUrl: String?
    public var artistName: String?
    public var artistId: Int64?
    public var publishTime: Int64?
    public var size: Int?

    public init(id: Int64, name: String, picUrl: String? = nil, artistName: String? = nil, artistId: Int64? = nil, publishTime: Int64? = nil, size: Int? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.artistName = artistName
        self.artistId = artistId
        self.publishTime = publishTime
        self.size = size
    }
}

public struct ArtistSummary: Equatable, Codable, Hashable, Sendable, Identifiable {
    public var id: Int64
    public var name: String
    public var picUrl: String?
    public var albumSize: Int?
    public var musicSize: Int?

    public init(id: Int64, name: String, picUrl: String? = nil, albumSize: Int? = nil, musicSize: Int? = nil) {
        self.id = id
        self.name = name
        self.picUrl = picUrl
        self.albumSize = albumSize
        self.musicSize = musicSize
    }
}

public enum CoverUrls {
    public static func small(_ url: String?) -> String? { applyParam(url, 640) }
    public static func large(_ url: String?) -> String? { applyParam(url, 1080) }

    private static func applyParam(_ url: String?, _ px: Int) -> String? {
        guard let url, url.hasPrefix("http") else { return url }
        if url.contains("?param=") || url.contains("&param=") { return url }
        return url.contains("?") ? "\(url)&param=\(px)y\(px)" : "\(url)?param=\(px)y\(px)"
    }
}
