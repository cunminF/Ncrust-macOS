import SwiftUI
import NcrustCore
import NcrustNetwork
import NcrustPlaylist

struct PlaylistDetailView: View {
    let playlistId: Int64
    var fallbackTitle: String = "歌单详情"
    let app: AppModel

    @State private var detail: PlaylistDetailData?
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var descriptionExpanded = false
    @State private var editMode = false
    @State private var editSubMode = 0
    @State private var editSelection: Set<Int64> = []
    @State private var reorderDraft: [Song] = []
    @State private var reorderDirty = false

    private var cache: DetailMemoryCache { DetailMemoryCache.shared }

    var body: some View {
        Group {
            if let detail {
                content(for: detail)
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载歌单…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText {
                ContentUnavailableView("歌单加载失败", systemImage: "exclamationmark.triangle", description: Text(errorText))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(detail?.name ?? fallbackTitle)
        .task(id: playlistId) {
            editMode = false
            editSubMode = 0
            editSelection.removeAll()
            reorderDirty = false
            detail = cache.playlist(id: playlistId)
            reorderDraft = detail?.songs ?? []
            await load(force: detail != nil)
            if app.settings.playlistManagementEnabled && app.playlistManager.library == nil {
                app.playlistManager.refreshLibrary()
            }
        }
        .onChange(of: app.playlistManager.revision) { _, _ in
            Task { await load(force: true) }
        }
        .onChange(of: app.likeSyncBusy) { _, busy in
            guard !busy else { return }
            if let d = detail, app.isLikedPlaylist(detailId: d.id, specialType: d.specialType) {
                Task { await load(force: true) }
            }
        }
    }

    private func load(force: Bool) async {
        if !force { isLoading = true }
        defer { isLoading = false }
        do {
            let fetched = try await app.client.getPlaylistDetail(playlistId: playlistId)
            cache.putPlaylist(id: playlistId, value: fetched)
            detail = fetched
            errorText = nil
            if !reorderDirty { reorderDraft = fetched.songs }
            editSelection.formIntersection(Set(fetched.songs.map(\.id)))
        } catch {
            app.noteCaughtError(error)
            if detail == nil {
                errorText = error.localizedDescription
            } else {
                app.player.showNotice("歌单刷新失败，已保留缓存内容")
            }
        }
    }

    private func isOwnedNormal(_ detail: PlaylistDetailData) -> Bool {
        let uid = app.sessionState.userId ?? 0
        return uid > 0 && detail.creatorUserId == uid && !detail.subscribed && detail.specialType == 0
    }

    private func canReorder(_ detail: PlaylistDetailData) -> Bool {
        isOwnedNormal(detail)
            && detail.isCompleteIDSnapshot
            && detail.isTrackMetadataComplete
            && detail.songs.count == detail.declaredTrackIds.count
            && Set(detail.songs.map(\.id)) == Set(detail.declaredTrackIds)
    }

    private func pendingRemovalIds(for detail: PlaylistDetailData) -> Set<Int64> {
        guard let cmd = app.playlistManager.pendingCommand, cmd.action == .remove, cmd.playlistId == detail.id else {
            return []
        }
        return app.playlistManager.isWorking ? Set(cmd.songIds) : []
    }

    private func orderedSelectedIds(in detail: PlaylistDetailData) -> [Int64] {
        detail.songs.map(\.id).filter { editSelection.contains($0) }
    }

    private func removeHandler(for detail: PlaylistDetailData) -> (([Song]) -> Void)? {
        guard !editMode, isOwnedNormal(detail), app.canUsePlaylistManagement else { return nil }
        return { chosen in
            app.requestRemoveSongsConfirm(playlistId: detail.id, playlistName: detail.name, songIds: chosen.map(\.id))
        }
    }

    private func enterEditMode(detail: PlaylistDetailData) {
        editSelection.removeAll()
        reorderDraft = detail.songs
        reorderDirty = false
        editSubMode = 0
        editMode = true
    }

    private func exitEditMode() {
        editMode = false
        editSubMode = 0
        editSelection.removeAll()
        reorderDraft = detail?.songs ?? []
        reorderDirty = false
    }

    private func moveReorderItem(from index: Int, to destination: Int) {
        guard reorderDraft.indices.contains(index), reorderDraft.indices.contains(destination) else { return }
        let item = reorderDraft.remove(at: index)
        reorderDraft.insert(item, at: destination)
        if let detail { reorderDirty = reorderDraft.map(\.id) != detail.songs.map(\.id) }
    }

    private func content(for detail: PlaylistDetailData) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 18) {
                CoverImageView(
                    urlString: detail.coverUrl,
                    localOverride: nil,
                    size: 112,
                    cornerRadius: 10
                )
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(detail.name)
                            .font(.title2.bold())
                            .lineLimit(2)
                        if isLoading {
                            ProgressView().controlSize(.mini)
                        }
                        if app.playlistManager.activeTargetPlaylistId == detail.id {
                            ProgressView()
                                .controlSize(.mini)
                                .help("正在同步歌单变更并读回确认…")
                        }
                    }
                    HStack(spacing: 10) {
                        if !detail.creatorName.isEmpty {
                            Text("歌单主：\(detail.creatorName)")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Text("\(detail.trackCount) 首")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if app.isLikedPlaylist(detailId: detail.id, specialType: detail.specialType) {
                            Text("点行尾红心取消喜欢")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if !app.pendingLikes.isEmpty {
                                Text("\(app.pendingLikes.count) 项待同步")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                                Button("重试") {
                                    app.retryPendingLikes()
                                }
                                .controlSize(.mini)
                                .disabled(app.likeSyncBusy)
                                .accessibilityLabel("重试待同步红心")
                            }
                        }
                        if detail.privacy == 10 {
                            Text("私密")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if !detail.isCompleteIDSnapshot || !detail.isTrackMetadataComplete {
                            Text("内容未加载完整（\(detail.songs.count)/\(max(detail.declaredTrackIds.count, detail.trackCount))）")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    HStack(spacing: 10) {
                        Button {
                            app.player.replaceQueueAndPlay(
                                songs: detail.songs,
                                startIndex: 0,
                                sourceId: "\(detail.id)",
                                sourceTitle: detail.name
                            )
                        } label: {
                            Label("播放全部", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(detail.songs.isEmpty || editMode)
                        .accessibilityLabel("播放歌单全部")

                        Button {
                            app.player.appendAllToQueue(songs: detail.songs)
                        } label: {
                            Label("加入队列", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        .buttonStyle(.bordered)
                        .disabled(detail.songs.isEmpty || editMode)

                        Button {
                            Task { await load(force: false) }
                        } label: {
                            Label("刷新", systemImage: "arrow.clockwise")
                        }
                        .disabled(isLoading || editMode)

                        if app.settings.playlistManagementEnabled && app.sessionState.isValid {
                            if isOwnedNormal(detail) {
                                if !editMode {
                                    Button("编辑曲目") {
                                        enterEditMode(detail: detail)
                                    }
                                    .buttonStyle(.bordered)
                                    .frame(width: 84)
                                    .accessibilityLabel("编辑曲目")

                                    Button("编辑信息") {
                                        app.openEditPlaylistSheet(playlistId: detail.id)
                                    }
                                    .buttonStyle(.bordered)
                                    .frame(width: 84)
                                    .accessibilityLabel("编辑歌单信息")
                                } else {
                                    Button("完成编辑") {
                                        exitEditMode()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .frame(width: 84)
                                    .accessibilityLabel("完成编辑曲目")
                                }
                            } else if detail.specialType == 0 {
                                let subscribed = app.playlistManager.subscriptionOf(id: detail.id) ?? detail.subscribed
                                Button(subscribed ? "已收藏" : "收藏歌单") {
                                    app.togglePlaylistSubscription(playlistId: detail.id, hintSubscribed: subscribed)
                                }
                                .buttonStyle(.bordered)
                                .accessibilityLabel(subscribed ? "取消收藏本歌单" : "收藏本歌单")
                            }
                        }
                    }
                    if !detail.description.isEmpty {
                        Text(detail.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(descriptionExpanded ? nil : 1)
                            .onTapGesture { descriptionExpanded.toggle() }
                    }
                }
                Spacer(minLength: 0)

                if isOwnedNormal(detail), app.settings.playlistManagementEnabled, app.sessionState.isValid, !editMode {
                    Menu("管理") {
                        Button("编辑信息…") {
                            app.openEditPlaylistSheet(playlistId: detail.id)
                        }
                        Button("删除歌单…", role: .destructive) {
                            app.requestDeletePlaylistConfirm(playlistId: detail.id, name: detail.name)
                        }
                    }
                    .menuStyle(.button)
                    .fixedSize()
                    .help("歌单管理菜单：编辑信息或删除歌单")
                    .accessibilityLabel("歌单管理菜单")
                    .padding(.top, 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()

            if editMode {
                editToolbar(for: detail)
                Divider()
            }

            if editMode && editSubMode == 1 {
                reorderContent(for: detail)
            } else {
                SongTableView(
                    songs: detail.songs,
                    contextSongs: detail.songs,
                    sourceId: "\(detail.id)",
                    sourceTitle: detail.name,
                    app: app,
                    showsAlbumColumn: true,
                    emptyMessage: "歌单暂无曲目",
                    externalSelection: editMode ? $editSelection : nil,
                    suppressPrimaryPlay: editMode,
                    removeFromPlaylist: removeHandler(for: detail),
                    dimmedIds: pendingRemovalIds(for: detail).union(detail.songs.filter { app.pendingLikes[$0.id] == false }.map(\.id))
                )
                .padding(.horizontal, 12)
            }
        }
    }

    private func editToolbar(for detail: PlaylistDetailData) -> some View {
        HStack(spacing: 10) {
            Picker("编辑方式", selection: $editSubMode) {
                Text("选择曲目").tag(0)
                Text("调整顺序").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 180)
            .disabled(reorderDirty)
            .accessibilityLabel("曲目编辑模式切换")

            if editSubMode == 0 {
                Text("已选 \(editSelection.count) 首")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 76, alignment: .leading)
                Spacer()
                Button("全选") {
                    editSelection = Set(detail.songs.map(\.id))
                }
                .disabled(editSelection.count == detail.songs.count || detail.songs.isEmpty)
                .accessibilityLabel("全选本歌单曲目")

                Button("加入其他歌单…") {
                    app.openAddToPlaylistPicker(songIds: orderedSelectedIds(in: detail), sourcePlaylistId: detail.id)
                }
                .disabled(editSelection.isEmpty || reorderDirty || app.playlistManager.isWorking)
                .accessibilityLabel("将所选曲目加入其他歌单")

                Button("移除出歌单…", role: .destructive) {
                    app.requestRemoveSongsConfirm(
                        playlistId: detail.id,
                        playlistName: detail.name,
                        songIds: orderedSelectedIds(in: detail)
                    )
                }
                .disabled(editSelection.isEmpty || reorderDirty || !detail.isCompleteIDSnapshot || app.playlistManager.isWorking)
                .accessibilityLabel("从本歌单移除所选曲目")
                .help(detail.isCompleteIDSnapshot ? "从云端歌单移除所选歌曲（不影响当前播放队列）" : "歌单 ID 快照不完整，为防误删而不开放移除")
            } else {
                Text(reorderDirty ? "顺序已修改，未保存到云端" : (canReorder(detail) ? "拖动行或点上下箭头调整顺序" : "当前不满足云端排序条件"))
                    .font(.callout)
                    .foregroundStyle(reorderDirty ? Color.orange : Color.secondary)
                Spacer()
                Button("放弃更改") {
                    reorderDraft = detail.songs
                    reorderDirty = false
                }
                .disabled(!reorderDirty || app.playlistManager.isWorking)
                .accessibilityLabel("放弃顺序更改")

                Button("保存顺序") {
                    app.requestSaveReorderConfirm(
                        playlistId: detail.id,
                        playlistName: detail.name,
                        orderedIds: reorderDraft.map(\.id)
                    )
                }
                .buttonStyle(.borderedProminent)
                .disabled(!reorderDirty || !canReorder(detail) || app.playlistManager.isWorking)
                .accessibilityLabel("保存调整后的云端顺序")
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 44)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private func reorderContent(for detail: PlaylistDetailData) -> some View {
        if !canReorder(detail) {
            ContentUnavailableView(
                "当前不可云端调整顺序",
                systemImage: "lock.shield",
                description: Text("仅本人普通歌单、完整 ID 快照且全部曲目元数据加载成功时才可整表保存顺序。请切回普通模式刷新歌单后再试。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(Array(reorderDraft.enumerated()), id: \.element.id) { index, song in
                    HStack(spacing: 10) {
                        Text("\(index + 1)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .leading)
                        CoverImageView(urlString: song.coverUrl, localOverride: app.localCoverURL(for: song.id), size: 28, cornerRadius: 5)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.name)
                                .font(.callout)
                                .lineLimit(1)
                            Text(song.artistsText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Button {
                            moveReorderItem(from: index, to: index - 1)
                        } label: {
                            Image(systemName: "arrow.up")
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == 0)
                        .accessibilityLabel("上移 \(song.name)")

                        Button {
                            moveReorderItem(from: index, to: index + 1)
                        } label: {
                            Image(systemName: "arrow.down")
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == reorderDraft.count - 1)
                        .accessibilityLabel("下移 \(song.name)")

                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                    .contextMenu {
                        Button("上移") { moveReorderItem(from: index, to: index - 1) }
                            .disabled(index == 0)
                        Button("下移") { moveReorderItem(from: index, to: index + 1) }
                            .disabled(index == reorderDraft.count - 1)
                    }
                }
                .onMove { source, destination in
                    reorderDraft.move(fromOffsets: source, toOffset: destination)
                    reorderDirty = reorderDraft.map(\.id) != detail.songs.map(\.id)
                }
            }
            .listStyle(.inset)
            .padding(.horizontal, 12)
        }
    }
}

struct AlbumDetailView: View {
    let albumId: Int64
    let app: AppModel

    @State private var detail: AlbumDetailData?
    @State private var isLoading = false
    @State private var errorText: String?

    var body: some View {
        Group {
            if let detail {
                content(for: detail)
            } else if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在加载专辑…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText {
                ContentUnavailableView("专辑加载失败", systemImage: "exclamationmark.triangle", description: Text(errorText))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(detail?.name ?? "专辑详情")
        .task(id: albumId) {
            detail = DetailMemoryCache.shared.album(id: albumId)
            await load()
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let fetched = try await app.client.getAlbumDetail(id: albumId)
            DetailMemoryCache.shared.putAlbum(id: albumId, value: fetched)
            detail = fetched
            errorText = nil
        } catch {
            app.noteCaughtError(error)
            if detail == nil { errorText = error.localizedDescription }
        }
    }

    private func content(for detail: AlbumDetailData) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 18) {
                CoverImageView(urlString: detail.coverUrl, size: 112, cornerRadius: 10)
                VStack(alignment: .leading, spacing: 8) {
                    Text(detail.name)
                        .font(.title2.bold())
                        .lineLimit(2)
                    HStack(spacing: 12) {
                        if let artistId = detail.artistId, artistId > 0 {
                            Button(detail.artistName) {
                                app.openArtist(id: artistId)
                            }
                            .buttonStyle(.link)
                        } else {
                            Text(detail.artistName).foregroundStyle(.secondary)
                        }
                        if let ts = detail.publishTime, ts > 0 {
                            Text(formatDate(ms: ts))
                                .foregroundStyle(.secondary)
                        }
                        Text("\(detail.songs.count) 首")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    HStack(spacing: 10) {
                        Button {
                            app.player.replaceQueueAndPlay(
                                songs: detail.songs,
                                startIndex: 0,
                                sourceId: "\(detail.id)",
                                sourceTitle: detail.name
                            )
                        } label: {
                            Label("播放全部", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(detail.songs.isEmpty)

                        Button {
                            app.player.appendAllToQueue(songs: detail.songs)
                        } label: {
                            Label("加入队列", systemImage: "text.line.first.and.arrowtriangle.forward")
                        }
                        .buttonStyle(.bordered)
                        .disabled(detail.songs.isEmpty)

                        Button("刷新") {
                            Task { await load() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .disabled(isLoading)
                    }
                    if !detail.description.isEmpty {
                        Text(detail.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)

            Divider()

            SongTableView(
                songs: detail.songs,
                contextSongs: detail.songs,
                sourceId: "\(detail.id)",
                sourceTitle: detail.name,
                app: app,
                showsAlbumColumn: false
            )
            .padding(.horizontal, 12)
        }
    }

    private func formatDate(ms: Int64) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }
}

struct ArtistDetailView: View {
    let artistId: Int64
    let app: AppModel

    @State private var detail: ArtistDetailData?
    @State private var isLoading = false
    @State private var errorText: String?
    @State private var selectedTab = 0

    private let albumColumns = [GridItem(.adaptive(minimum: 160, maximum: 180), spacing: 18)]

    var body: some View {
        Group {
            if let detail {
                VStack(spacing: 0) {
                    HStack(spacing: 20) {
                        CoverImageView(urlString: detail.artist.picUrl, size: 128, cornerRadius: 64)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(detail.artist.name)
                                .font(.largeTitle.bold())
                            HStack(spacing: 12) {
                                if let music = detail.artist.musicSize {
                                    Text("\(music) 首歌曲").foregroundStyle(.secondary)
                                }
                                if let albums = detail.artist.albumSize {
                                    Text("\(albums) 张专辑").foregroundStyle(.secondary)
                                }
                            }
                            .font(.callout)
                            Button("播放热门歌曲") {
                                app.player.replaceQueueAndPlay(
                                    songs: detail.hotSongs,
                                    startIndex: 0,
                                    sourceId: "\(detail.artist.id)",
                                    sourceTitle: "\(detail.artist.name) 热门歌曲"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(detail.hotSongs.isEmpty)
                        }
                        Spacer()
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                    Picker("内容", selection: $selectedTab) {
                        Text("热门歌曲（\(detail.hotSongs.count)）").tag(0)
                        Text("专辑（\(detail.albums.count)）").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 360)
                    .padding(.bottom, 12)

                    Divider()

                    if selectedTab == 0 {
                        SongTableView(
                            songs: detail.hotSongs,
                            contextSongs: detail.hotSongs,
                            sourceId: "\(detail.artist.id)",
                            sourceTitle: "\(detail.artist.name) 热门歌曲",
                            app: app,
                            showsAlbumColumn: true,
                            emptyMessage: "暂无热门歌曲数据"
                        )
                        .padding(.horizontal, 12)
                    } else {
                        ScrollView {
                            LazyVGrid(columns: albumColumns, alignment: .leading, spacing: 20) {
                                ForEach(detail.albums) { album in
                                    AlbumCardView(item: album, onOpen: { app.openAlbum(id: album.id) })
                                }
                            }
                            .padding(24)
                        }
                    }
                }
            } else if isLoading {
                ProgressView("正在加载歌手…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorText {
                ContentUnavailableView("歌手加载失败", systemImage: "exclamationmark.triangle", description: Text(errorText))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(detail?.artist.name ?? "歌手详情")
        .task(id: artistId) {
            detail = DetailMemoryCache.shared.artist(id: artistId)
            await load()
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let fetched = try await app.client.getArtistDetail(id: artistId)
            DetailMemoryCache.shared.putArtist(id: artistId, value: fetched)
            detail = fetched
            errorText = nil
        } catch {
            app.noteCaughtError(error)
            if detail == nil { errorText = error.localizedDescription }
        }
    }
}
