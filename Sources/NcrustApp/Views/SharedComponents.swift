import AppKit
import Foundation
import SwiftUI
import NcrustCore

func formatDuration(_ ms: Int64) -> String {
    let totalSeconds = max(0, Int(ms / 1000))
    let hours = totalSeconds / 3600
    let minutes = (totalSeconds % 3600) / 60
    let seconds = totalSeconds % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
    return String(format: "%d:%02d", minutes, seconds)
}

@MainActor
final class ImageMemoryCache {
    static let shared = ImageMemoryCache()
    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 400
    }

    func image(for key: String) -> NSImage? { cache.object(forKey: key as NSString) }
    func set(_ image: NSImage, for key: String) { cache.setObject(image, forKey: key as NSString) }
}

struct CoverImageView: View {
    let urlString: String?
    var localOverride: URL? = nil
    var size: CGFloat = 40
    var cornerRadius: CGFloat = 6

    @State private var image: NSImage?

    private var effectiveKey: String {
        if let localOverride { return "local:\(localOverride.path)" }
        return urlString ?? ""
    }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .fill(Color(nsColor: .quaternaryLabelColor).opacity(0.25))
                    Image(systemName: "music.note")
                        .foregroundStyle(.secondary)
                        .font(.system(size: max(10, size * 0.38)))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .task(id: effectiveKey) {
            await loadImage()
        }
    }

    private func loadImage() async {
        let key = effectiveKey
        guard !key.isEmpty else {
            image = nil
            return
        }
        if let cached = ImageMemoryCache.shared.image(for: key) {
            image = cached
            return
        }
        if let localOverride {
            let loaded = await Task.detached(priority: .userInitiated) { () -> NSImage? in
                NSImage(contentsOf: localOverride)
            }.value
            if !Task.isCancelled, key == effectiveKey, let loaded {
                ImageMemoryCache.shared.set(loaded, for: key)
                image = loaded
            }
            return
        }
        guard let urlString, let url = URL(string: CoverUrls.small(urlString) ?? urlString), urlString.hasPrefix("http") else {
            image = nil
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard !Task.isCancelled, key == effectiveKey, let loaded = NSImage(data: data) else { return }
            ImageMemoryCache.shared.set(loaded, for: key)
            image = loaded
        } catch {
            // 保留占位图，不中断列表
        }
    }
}

/// 可点击的红心按钮：实心粉心表示已喜欢，空心表示未喜欢；点击直接切换并走 xeapi 同步队列。
struct SongHeartButton: View {
    let app: AppModel
    let song: Song
    var iconSize: CGFloat = 13
    var customAccessibilityLabel: String? = nil

    var body: some View {
        let liked = app.isLiked(song.id)
        let pending = app.pendingLikes[song.id] != nil
        Button {
            app.toggleLike(song: song)
        } label: {
            Image(systemName: liked ? "heart.fill" : "heart")
                .font(.system(size: iconSize, weight: liked ? .semibold : .regular))
                .foregroundStyle(liked ? Color.pink : Color.secondary.opacity(0.85))
                .frame(width: max(24, iconSize + 12), height: max(24, iconSize + 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help((liked ? "取消红心（从「我喜欢的音乐」移除）" : "点红心（加入「我喜欢的音乐」）") + (pending ? " · 正在同步到云端…" : ""))
        .accessibilityLabel(customAccessibilityLabel ?? (liked ? "取消红心 \(song.name)" : "红心 \(song.name)"))
    }
}

/// 原生 macOS 歌曲表格：支持双击播放、右键/多选菜单、红心、下载与收藏、跳转专辑与歌手。
struct SongTableView: View {
    let songs: [Song]
    let contextSongs: [Song]
    let sourceId: String
    let sourceTitle: String
    let app: AppModel
    var showsAlbumColumn: Bool = true
    var emptyMessage: String = "暂无歌曲"
    var externalSelection: Binding<Set<Int64>>? = nil
    var suppressPrimaryPlay: Bool = false
    var removeFromPlaylist: (([Song]) -> Void)? = nil
    var dimmedIds: Set<Int64> = []

    @State private var internalSelectedIds: Set<Int64> = []

    private var selectionBinding: Binding<Set<Int64>> {
        externalSelection ?? $internalSelectedIds
    }

    private var displayedSongs: [Song] {
        songs
    }

    var body: some View {
        if showsAlbumColumn {
            decorated(Table(displayedSongs, selection: selectionBinding) {
                TableColumn("歌曲") { song in songCell(song) }
                    .width(min: 220, ideal: 320, max: 520)
                TableColumn("歌手") { song in artistCell(song) }
                    .width(min: 100, ideal: 150, max: 240)
                TableColumn("专辑") { song in albumCell(song) }
                    .width(min: 120, ideal: 200, max: 320)
                TableColumn("时长") { song in durationCell(song) }
                    .width(56)
                TableColumn("红心") { song in SongHeartButton(app: app, song: song) }
                    .width(42)
            })
        } else {
            decorated(Table(displayedSongs, selection: selectionBinding) {
                TableColumn("歌曲") { song in songCell(song) }
                    .width(min: 240, ideal: 360, max: 560)
                TableColumn("歌手") { song in artistCell(song) }
                    .width(min: 100, ideal: 150, max: 240)
                TableColumn("时长") { song in durationCell(song) }
                    .width(56)
                TableColumn("红心") { song in SongHeartButton(app: app, song: song) }
                    .width(42)
            })
        }
    }

    private func decorated<T: View>(_ table: T) -> some View {
        table
            .contextMenu(forSelectionType: Int64.self, menu: { ids in
                contextMenuItems(for: resolveSongs(forIds: ids))
            }, primaryAction: { ids in
                guard !suppressPrimaryPlay else { return }
                let chosen = resolveSongs(forIds: ids)
                if let first = chosen.first {
                    playSongInContext(first)
                }
            })
            .overlay {
                if songs.isEmpty {
                    ContentUnavailableView(emptyMessage, systemImage: "music.note")
                }
            }
    }

    private func songCell(_ song: Song) -> some View {
        HStack(spacing: 8) {
            CoverImageView(
                urlString: song.coverUrl,
                localOverride: app.localCoverURL(for: song.id),
                size: 30,
                cornerRadius: 5
            )
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(song.name)
                        .lineLimit(1)
                        .fontWeight(isCurrent(song.id) ? .semibold : .regular)
                        .foregroundStyle(isCurrent(song.id) ? Color.accentColor : Color.primary)
                    if let st = song.privilege?.st, st < 0 {
                        Text("无版权")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .background(Color.gray.opacity(0.18), in: Capsule())
                            .foregroundStyle(.secondary)
                    } else if song.privilege?.fee == 1 {
                        Text("VIP")
                            .font(.caption2)
                            .padding(.horizontal, 4)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .opacity(dimmedIds.contains(song.id) ? 0.4 : 1.0)
    }

    private func artistCell(_ song: Song) -> some View {
        Text(song.artistsText.isEmpty ? "-" : song.artistsText)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private func albumCell(_ song: Song) -> some View {
        Text(song.album?.name ?? "-")
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private func durationCell(_ song: Song) -> some View {
        Text(song.durationMs > 0 ? formatDuration(song.durationMs) : "-")
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .font(.callout)
    }

    private func isCurrent(_ id: Int64) -> Bool {
        app.player.currentSong?.id == id
    }

    private func resolveSongs(forIds ids: Set<Int64>) -> [Song] {
        let list = displayedSongs.filter { ids.contains($0.id) }
        if list.isEmpty, let firstId = ids.first, let found = songs.first(where: { $0.id == firstId }) {
            return [found]
        }
        return list
    }

    private func playSongInContext(_ song: Song) {
        if contextSongs.count > 1 || contextSongs.first?.id != song.id || contextSongs.count == songs.count {
            app.player.replaceQueueAndPlay(
                songs: contextSongs.isEmpty ? songs : contextSongs,
                startId: song.id,
                sourceId: sourceId,
                sourceTitle: sourceTitle
            )
        } else {
            app.player.playNow(song: song)
        }
    }

    @ViewBuilder
    private func contextMenuItems(for chosen: [Song]) -> some View {
        if chosen.isEmpty {
            EmptyView()
        } else {
            Button(chosen.count > 1 ? "播放所选（\(chosen.count) 首）" : "播放") {
                if chosen.count == 1 {
                    playSongInContext(chosen[0])
                } else {
                    app.player.replaceQueueAndPlay(
                        songs: chosen,
                        startIndex: 0,
                        sourceId: sourceId,
                        sourceTitle: sourceTitle
                    )
                }
            }
            Button("下一首播放") {
                if chosen.count == 1 {
                    app.player.insertNext(song: chosen[0])
                } else {
                    app.player.insertNextBatch(chosen)
                }
            }
            Button("加入队列") {
                app.player.appendAllToQueue(songs: chosen)
            }
            if app.settings.playlistManagementEnabled && app.sessionState.isValid {
                Divider()
                Button("添加到歌单…") {
                    app.openAddToPlaylistPicker(songIds: chosen.map(\.id))
                }
                .accessibilityLabel(chosen.count > 1 ? "将所选 \(chosen.count) 首添加到歌单" : "添加到歌单")
                if let removeFromPlaylist {
                    Button("从本歌单移除…", role: .destructive) {
                        removeFromPlaylist(chosen)
                    }
                }
            }
            Divider()
            Button("下载") {
                app.requestDownload(songs: chosen)
            }
            if chosen.count == 1, let only = chosen.first {
                Button(app.isLiked(only.id) ? "取消红心" : "设为红心（喜欢）") {
                    app.toggleLike(song: only)
                }
            } else {
                Button("将所选设为红心（喜欢）") {
                    for song in chosen where !app.isLiked(song.id) {
                        app.setLike(song: song, like: true)
                    }
                }
                Button("取消所选红心") {
                    for song in chosen where app.isLiked(song.id) {
                        app.setLike(song: song, like: false)
                    }
                }
            }
            Divider()
            if let albumId = chosen.first?.album?.id, albumId > 0 {
                Button("查看专辑") {
                    app.openAlbum(id: albumId)
                }
            }
            ForEach(Array(uniqueArtistRefs(from: chosen)), id: \.id) { artist in
                Button("查看歌手：\(artist.name)") {
                    app.openArtist(id: artist.id ?? 0)
                }
            }
        }
    }

    private func uniqueArtistRefs(from chosen: [Song]) -> [ArtistItem] {
        var seen = Set<Int64>()
        var out: [ArtistItem] = []
        for song in chosen {
            for artist in song.artists ?? [] {
                if let aid = artist.id, aid > 0, !seen.contains(aid) {
                    seen.insert(aid)
                    out.append(ArtistItem(id: aid, name: artist.name))
                    if out.count >= 3 { return out }
                }
            }
        }
        return out
    }
}

struct PlaylistCardView: View {
    let item: PlaylistSummary
    let onOpen: () -> Void
    var onPlayAll: (() -> Void)? = nil
    var app: AppModel? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            CoverImageView(urlString: item.coverUrl, size: 150, cornerRadius: 10)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .overlay(alignment: .bottomTrailing) {
                    if let onPlayAll {
                        Button(action: onPlayAll) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.accentColor, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .padding(8)
                        .help("播放歌单")
                    }
                }
            Text(item.name)
                .font(.callout.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            HStack(spacing: 6) {
                if item.trackCount > 0 {
                    Text("\(item.trackCount) 首")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let creator = item.creatorName, !creator.isEmpty {
                    Text("· \(creator)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(width: 160)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onOpen() }
        .contextMenu {
            if let app {
                PlaylistContextMenuContent(app: app, item: item, onOpen: onOpen, onPlayAll: onPlayAll)
            } else {
                Button("打开歌单", action: onOpen)
                if let onPlayAll {
                    Button("播放歌单", action: onPlayAll)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct AlbumCardView: View {
    let item: AlbumSummary
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CoverImageView(urlString: item.picUrl, size: 150, cornerRadius: 10)
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
            Text(item.name)
                .font(.callout.weight(.medium))
                .lineLimit(2)
            if let artist = item.artistName, !artist.isEmpty {
                Text(artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(width: 160)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onOpen() }
        .contextMenu {
            Button("打开专辑", action: onOpen)
        }
    }
}
