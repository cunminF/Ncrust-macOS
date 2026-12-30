import Foundation
import NcrustCore

extension AppModel {

    func openPlaylist(_ item: PlaylistSummary) {
        detailPath.append(.playlist(item))
    }

    func openAlbum(id: Int64) {
        detailPath.append(.album(id))
    }

    func openArtist(id: Int64) {
        detailPath.append(.artist(id))
    }

    func requestDownload(songs: [Song]) {
        guard !songs.isEmpty else { return }
        let added = offline.enqueue(songs: songs)
        if added > 0 {
            player.showNotice("已将 \(added) 首加入下载队列")
        } else {
            player.showNotice("所选歌曲已在下载队列中")
        }
    }

    func localCoverURL(for songId: Int64) -> URL? {
        localCoverLookupById?(songId)
    }
}
