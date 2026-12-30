import SwiftUI
import NcrustCore
import NcrustNetwork

/// 库页、首页推荐、搜索歌单卡片共用的右键菜单项（对齐上游「各页同一张歌单操作表」）。
struct PlaylistContextMenuContent: View {
    let app: AppModel
    let item: PlaylistSummary
    var onOpen: (() -> Void)? = nil
    var onPlayAll: (() -> Void)? = nil

    var body: some View {
        Button("打开歌单") {
            if let onOpen { onOpen() } else { app.openPlaylist(item) }
        }
        Button("播放歌单") {
            if let onPlayAll {
                onPlayAll()
            } else {
                fetchThen { detail in
                    app.player.replaceQueueAndPlay(
                        songs: detail.songs,
                        startIndex: 0,
                        sourceId: "\(detail.id)",
                        sourceTitle: detail.name
                    )
                }
            }
        }
        Button("下一首播放") {
            fetchThen { detail in app.player.insertNextBatch(detail.songs) }
        }
        Button("加入队列") {
            fetchThen { detail in app.player.appendAllToQueue(songs: detail.songs) }
        }

        if app.settings.playlistManagementEnabled && app.sessionState.isValid {
            Divider()
            let uid = app.sessionState.userId ?? 0
            if item.isOwnedBy(userId: uid) {
                Button("编辑信息…") {
                    app.openEditPlaylistSheet(playlistId: item.id)
                }
                Button("删除歌单…", role: .destructive) {
                    app.requestDeletePlaylistConfirm(playlistId: item.id, name: item.name)
                }
            } else if item.specialType == 0 {
                let subscribed = app.playlistManager.subscriptionOf(id: item.id) ?? item.subscribed
                Button(subscribed ? "取消收藏歌单" : "收藏歌单") {
                    app.togglePlaylistSubscription(playlistId: item.id, hintSubscribed: subscribed)
                }
            }
        }
    }

    private func fetchThen(_ action: @escaping @MainActor (PlaylistDetailData) -> Void) {
        let client = app.client
        let player = app.player
        Task { @MainActor in
            do {
                let detail = try await client.getPlaylistDetail(playlistId: item.id)
                DetailMemoryCache.shared.putPlaylist(id: item.id, value: detail)
                guard !detail.songs.isEmpty else {
                    player.showNotice("歌单暂无曲目")
                    return
                }
                action(detail)
            } catch {
                app.noteCaughtError(error)
                player.showNotice("歌单加载失败，请稍后重试")
            }
        }
    }
}
