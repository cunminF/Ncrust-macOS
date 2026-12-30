import Foundation
import NcrustNetwork

/// 详情内存缓存（LRU 上限 32，思路对齐 ContentCache；只缓存在内存，落盘由 AppPersistence 负责）。
@MainActor
final class DetailMemoryCache {
    static let shared = DetailMemoryCache()

    private var playlistCache: [Int64: PlaylistDetailData] = [:]
    private var playlistOrder: [Int64] = []
    private var albumCache: [Int64: AlbumDetailData] = [:]
    private var albumOrder: [Int64] = []
    private var artistCache: [Int64: ArtistDetailData] = [:]
    private var artistOrder: [Int64] = []

    private let maxEntries = 32

    func playlist(id: Int64) -> PlaylistDetailData? { playlistCache[id] }
    func putPlaylist(id: Int64, value: PlaylistDetailData) {
        if playlistCache[id] == nil { playlistOrder.append(id) }
        playlistCache[id] = value
        while playlistOrder.count > maxEntries {
            let removed = playlistOrder.removeFirst()
            playlistCache.removeValue(forKey: removed)
        }
    }

    func invalidatePlaylist(id: Int64) {
        playlistCache.removeValue(forKey: id)
        playlistOrder.removeAll { $0 == id }
    }

    func invalidateAllPlaylists() {
        playlistCache.removeAll()
        playlistOrder.removeAll()
    }

    func album(id: Int64) -> AlbumDetailData? { albumCache[id] }
    func putAlbum(id: Int64, value: AlbumDetailData) {
        if albumCache[id] == nil { albumOrder.append(id) }
        albumCache[id] = value
        while albumOrder.count > maxEntries {
            let removed = albumOrder.removeFirst()
            albumCache.removeValue(forKey: removed)
        }
    }

    func artist(id: Int64) -> ArtistDetailData? { artistCache[id] }
    func putArtist(id: Int64, value: ArtistDetailData) {
        if artistCache[id] == nil { artistOrder.append(id) }
        artistCache[id] = value
        while artistOrder.count > maxEntries {
            let removed = artistOrder.removeFirst()
            artistCache.removeValue(forKey: removed)
        }
    }

    func invalidateAll() {
        playlistCache.removeAll(); playlistOrder.removeAll()
        albumCache.removeAll(); albumOrder.removeAll()
        artistCache.removeAll(); artistOrder.removeAll()
    }
}
