import SwiftUI
import NcrustCore
import NcrustPlaylist

struct LibraryView: View {
    let app: AppModel
    @State private var confirmLogout = false
    @State private var refreshing = false
    @State private var batchSelecting = false
    @State private var batchSelectedIds: Set<Int64> = []

    private let albumColumns = [GridItem(.adaptive(minimum: 160, maximum: 180), spacing: 18)]

    var body: some View {
        VStack(spacing: 0) {
            if app.playlistManager.batch.visible {
                batchStatusBanner
            }
            ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                HStack {
                    Text("我的音乐库")
                        .font(.largeTitle.bold())
                    Spacer()
                    if app.sessionState.isValid {
                        Button {
                            refreshing = true
                            Task {
                                await app.refreshPlaylistsAndAlbums()
                                refreshing = false
                            }
                        } label: {
                            Label("刷新列表", systemImage: "arrow.clockwise")
                        }
                        .disabled(refreshing)
                    }
                }

                if app.sessionState.isValid {
                    profileCard
                    playlistsSection
                    albumsSection
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "person.crop.circle")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary)
                        Text(app.sessionState.stateName == "expired" ? "登录已失效，请重新登录" : "尚未登录")
                            .font(.headline)
                        Text("登录后可查看你的歌单、收藏的专辑和每日推荐。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 12) {
                            if app.sessionState.stateName == "expired" {
                                Button("重新验证当前 Cookie") {
                                    Task { await app.refreshSession(force: true) }
                                }
                            }
                            Button("登录账号") {
                                app.loginSheetPresented = true
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityLabel("音乐库登录按钮")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(40)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding(24)
            }
        }
        .onChange(of: app.playlistManager.revision) { _, _ in
            batchSelectedIds.formIntersection(Set(app.userPlaylists.map(\.id)))
        }
        .onChange(of: app.settings.playlistManagementEnabled) { _, on in
            if !on {
                batchSelecting = false
                batchSelectedIds.removeAll()
            }
        }
    }

    private var batchStatusBanner: some View {
        let batch = app.playlistManager.batch
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(batch.statusText)
                    .font(.callout)
                    .foregroundStyle(batch.failed > 0 ? Color.red : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !batch.running {
                    Button("关闭") { app.playlistManager.dismissBatch() }
                        .controlSize(.small)
                        .accessibilityLabel("关闭批量删除汇总")
                }
            }
            if batch.running {
                ProgressView(value: Double(batch.done), total: Double(max(1, batch.total)))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(batch.failed > 0 ? Color.red.opacity(0.08) : Color.accentColor.opacity(0.08))
        .accessibilityElement(children: .contain)
    }

    private var profileCard: some View {
        HStack(spacing: 16) {
            CoverImageView(
                urlString: app.sessionState.avatarUrl,
                size: 60,
                cornerRadius: 30
            )
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(app.sessionState.nickname ?? "网易云用户")
                        .font(.title3.bold())
                    if app.sessionState.vip.stateName == "active" {
                        Text(app.sessionState.vip.kind == .svip ? "SVIP" : "VIP")
                            .font(.caption.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.red.opacity(0.14), in: Capsule())
                            .foregroundStyle(.red)
                    }
                }
                Text("UID: \(app.sessionState.userId.map(String.init) ?? "-")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("退出登录") {
                confirmLogout = true
            }
            .buttonStyle(.bordered)
            .confirmationDialog("确定退出当前账号？", isPresented: $confirmLogout) {
                Button("退出登录", role: .destructive) {
                    app.logout()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出会清除本机保存的登录凭证；未播放完的队列保留。")
            }
        }
        .padding(18)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
    }

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("歌单（\(app.userPlaylists.count) 个）")
                    .font(.title2.bold())
                Spacer()
                if app.settings.playlistManagementEnabled {
                    Button {
                        app.openNewPlaylistSheet()
                    } label: {
                        Label("新建歌单", systemImage: "plus")
                    }
                    .accessibilityLabel("新建歌单")

                    Button(batchSelecting ? "取消多选" : "多选") {
                        batchSelecting.toggle()
                        batchSelectedIds.removeAll()
                    }
                    .accessibilityLabel(batchSelecting ? "退出歌单多选" : "歌单多选")
                }
            }

            if batchSelecting && app.settings.playlistManagementEnabled {
                HStack(spacing: 12) {
                    Text("已选 \(batchSelectedIds.count) 个本人普通歌单")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("全选本人普通歌单") {
                        batchSelectedIds = Set(ownedNormalPlaylists.map(\.id))
                    }
                    .disabled(ownedNormalPlaylists.isEmpty)
                    .accessibilityLabel("全选本人普通歌单")
                    Button("删除所选", role: .destructive) {
                        app.requestDeleteMultiplePlaylistsConfirm(ids: Array(batchSelectedIds))
                    }
                    .disabled(batchSelectedIds.isEmpty || app.playlistManager.batch.running)
                    .accessibilityLabel("删除所选歌单")
                }
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }

            if app.userPlaylists.isEmpty {
                Text(app.libraryLoaded ? "暂无歌单" : "正在加载歌单…")
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(app.userPlaylists) { item in
                        if batchSelecting && app.settings.playlistManagementEnabled {
                            batchSelectableRow(item)
                        } else {
                            normalPlaylistRow(item)
                        }
                    }
                }
            }
        }
    }

    private var ownedNormalPlaylists: [PlaylistSummary] {
        let uid = app.sessionState.userId ?? 0
        return app.userPlaylists.filter { $0.isOwnedBy(userId: uid) }
    }

    private func batchSelectableRow(_ item: PlaylistSummary) -> some View {
        let owned = item.isOwnedBy(userId: app.sessionState.userId ?? 0)
        let selected = batchSelectedIds.contains(item.id)
        return Button {
            guard owned else { return }
            if selected { batchSelectedIds.remove(item.id) } else { batchSelectedIds.insert(item.id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: owned ? (selected ? "checkmark.circle.fill" : "circle") : "minus.circle")
                    .foregroundStyle(owned ? (selected ? Color.accentColor : Color.secondary) : Color.secondary.opacity(0.4))
                    .font(.system(size: 16))
                    .frame(width: 20)
                playlistRowLabel(item)
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(owned ? 1 : 0.45)
        .disabled(!owned)
        .accessibilityLabel(owned ? "选择歌单 \(item.name)" : "特殊或他人歌单不可删除 \(item.name)")
    }

    private func normalPlaylistRow(_ item: PlaylistSummary) -> some View {
        Button {
            app.openPlaylist(item)
        } label: {
            HStack(spacing: 12) {
                playlistRowLabel(item)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开歌单 \(item.name)")
        .contextMenu {
            PlaylistContextMenuContent(app: app, item: item)
        }
    }

    private func playlistRowLabel(_ item: PlaylistSummary) -> some View {
        HStack(spacing: 12) {
            CoverImageView(
                urlString: item.coverUrl.isEmpty ? nil : item.coverUrl,
                size: 46,
                cornerRadius: 6
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if item.isLikedPlaylist {
                        Text("红心歌单")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.pink.opacity(0.15), in: Capsule())
                            .foregroundStyle(.pink)
                    }
                }
                Text(subtitle(for: item))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var albumsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("收藏的专辑（\(app.subscribedAlbums.count)）")
                .font(.title2.bold())
            if app.subscribedAlbums.isEmpty {
                Text("暂无收藏专辑或正在加载")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: albumColumns, alignment: .leading, spacing: 18) {
                    ForEach(app.subscribedAlbums) { album in
                        AlbumCardView(item: album, onOpen: { app.openAlbum(id: album.id) })
                    }
                }
            }
        }
    }

    private func subtitle(for item: PlaylistSummary) -> String {
        var parts = ["\(item.trackCount) 首"]
        if item.specialType != 0 {
            parts.append("特殊歌单")
        } else if item.isOwnedBy(userId: app.sessionState.userId ?? 0) {
            parts.append("我创建")
        } else if item.subscribed {
            parts.append("我收藏")
        }
        if !item.creatorName.isNullOrEmpty {
            parts.append("by \(item.creatorName ?? "")")
        }
        return parts.joined(separator: " · ")
    }
}

private extension Optional where Wrapped == String {
    var isNullOrEmpty: Bool { self?.isEmpty != false }
}

struct LikedSongsView: View {
    let app: AppModel
    @State private var likedPlaylistId: Int64?
    @State private var errorText: String?

    var body: some View {
        Group {
            if let pid = likedPlaylistId {
                PlaylistDetailView(playlistId: pid, fallbackTitle: "我喜欢的音乐", app: app)
            } else if app.sessionState.isValid {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在定位「我喜欢的音乐」歌单…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("尚未登录", systemImage: "heart", description: Text("登录后可查看并播放「我喜欢的音乐」"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: app.sessionState.isValid ? (app.sessionState.userId ?? 0) : -1) {
            likedPlaylistId = nil
            guard let uid = app.sessionState.userId, app.sessionState.isValid else { return }
            if let cached = app.userPlaylists.first(where: { $0.isLikedPlaylist })?.id {
                likedPlaylistId = cached
                return
            }
            if let found = await app.client.getLikedPlaylistId(uid: uid) {
                likedPlaylistId = found
            } else {
                errorText = "未找到「我喜欢的音乐」歌单"
            }
        }
    }
}
