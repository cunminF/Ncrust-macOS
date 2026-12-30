import SwiftUI
import NcrustCore
import NcrustPlaylist

struct RootView: View {
    let app: AppModel

    @State private var playerProgress: CGFloat = 0
    @State private var coverFrames: [String: CGRect] = [:]

    private var selectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { app.sidebarSelection },
            set: { newValue in
                if let newValue {
                    if newValue != app.sidebarSelection {
                        app.detailPath.removeAll()
                    }
                    app.sidebarSelection = newValue
                }
            }
        )
    }

    var body: some View {
        baseSplitContent
            .coordinateSpace(name: "ncrustWindowSpace")
            .accessibilityHidden(playerProgress >= 0.5)
            .allowsHitTesting(playerProgress < 0.5)
            .overlay(alignment: .topLeading) {
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        FullPlayerView(app: app, isCollapsedForLayout: playerProgress <= 0.01)
                            .equatable()
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .ignoresSafeArea(edges: .bottom)
                            .offset(y: (1 - playerProgress) * (geo.size.height + 120))

                        sharedFloatingCover(in: geo.size)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .ignoresSafeArea(edges: .bottom)
                    .clipped()
                    .allowsHitTesting(playerProgress >= 0.5)
                }
                .ignoresSafeArea(edges: .bottom)
                .accessibilityHidden(playerProgress < 0.5)
            }
            .onPreferenceChange(CoverSlotFrameKey.self) { frames in
                coverFrames = frames
            }
            .onChange(of: app.playerExpanded) { _, expanded in
                withAnimation(.timingCurve(0.28, 0.6, 0.24, 1, duration: 0.42)) {
                    playerProgress = expanded ? 1 : 0
                }
            }
            .overlay(alignment: .topTrailing) {
                if let notice = app.playlistManager.notice {
                    playlistNoticeBanner(notice)
                        .padding(.top, 64)
                        .padding(.trailing, 20)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: app.playlistManager.notice)
            .onChange(of: app.playlistManager.notice) { _, newNotice in
                guard let notice = newNotice, notice.kind == .deleted, let pid = notice.playlistId else { return }
                if case .playlist(let current) = app.detailPath.last, current.id == pid {
                    app.detailPath.removeLast()
                }
            }
        .background(PlaylistWindowPresenter(app: app))
        .alert(
            app.playlistConfirm?.title ?? "确认操作",
            isPresented: Binding(
                get: { app.playlistConfirm != nil },
                set: { newValue in if !newValue { app.playlistConfirm = nil } }
            ),
            presenting: app.playlistConfirm
        ) { prompt in
            Button(prompt.confirmTitle, role: prompt.isDestructive ? .destructive : nil) {
                app.executePlaylistConfirm(prompt)
            }
            .accessibilityLabel(prompt.confirmTitle)
            Button("取消", role: .cancel) {}
        } message: { prompt in
            Text(prompt.message)
        }
        .sheet(isPresented: Binding(
            get: { app.loginSheetPresented },
            set: { app.loginSheetPresented = $0 }
        )) {
            LoginSheetView(app: app)
        }
        .searchable(
            text: Binding(
                get: { app.search.keyword },
                set: { app.search.keyword = $0 }
            ),
            placement: .toolbar,
            prompt: "搜索音乐"
        )
        .onSubmit(of: .search) {
            app.sidebarSelection = .search
            app.detailPath.removeAll()
            app.search.submitImmediate()
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    app.inspectorPresented.toggle()
                } label: {
                    Label("播放队列", systemImage: "list.bullet")
                }
                .help("显示或隐藏右侧播放队列")
                .accessibilityLabel("切换队列侧栏")
            }
        }
    }

    @ViewBuilder
    private func sharedFloatingCover(in windowSize: CGSize) -> some View {
        let p = min(1, max(0, playerProgress))
        let mini = coverFrames["mini"] ?? CGRect(x: 14, y: windowSize.height - 66, width: 46, height: 46)
        let bigLocal = coverFrames["bigLocal"] ?? CGRect(x: 56, y: 80, width: 280, height: 280)

        let cx = mini.midX + (bigLocal.midX - mini.midX) * p
        let cy = mini.midY + (bigLocal.midY - mini.midY) * p
        let visualSide = 46 + (280 - 46) * p
        let scale = visualSide / 280.0
        let visualCorner: CGFloat = 6 + (14 - 6) * p
        let cornerInBaseSpace = visualCorner / max(scale, 0.01)

        let song = app.player.currentSong
        let localCover = song.flatMap { app.localCoverURL(for: $0.id) }

        CoverImageView(
            urlString: song?.coverUrl,
            localOverride: localCover,
            size: 280,
            cornerRadius: cornerInBaseSpace
        )
        .shadow(color: .black.opacity(0.18 * p), radius: 18 * p, y: 8 * p)
        .scaleEffect(scale, anchor: .center)
        .position(x: cx, y: cy)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var baseSplitContent: some View {
        NavigationSplitView {
            List(selection: selectionBinding) {
                Section("探索") {
                    Label("发现首页", systemImage: SidebarSection.home.icon).tag(SidebarSection.home)
                    Label("搜索", systemImage: SidebarSection.search.icon).tag(SidebarSection.search)
                }
                Section("我的音乐") {
                    Label("我的音乐库", systemImage: SidebarSection.library.icon).tag(SidebarSection.library)
                    Label("我喜欢的音乐", systemImage: SidebarSection.liked.icon).tag(SidebarSection.liked)
                }
                Section("识曲与下载") {
                    Label("听歌识曲", systemImage: SidebarSection.audioMatch.icon).tag(SidebarSection.audioMatch)
                    Label("离线下载", systemImage: SidebarSection.downloads.icon).tag(SidebarSection.downloads)
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 190, idealWidth: 210)
            .safeAreaInset(edge: .bottom) {
                sidebarAccountFooter
            }
        } detail: {
            VStack(spacing: 0) {
                if app.sessionState.stateName == "expired" {
                    sessionExpiredBanner
                }
                NavigationStack(path: detailPathBinding) {
                    sectionRootView
                        .navigationDestination(for: AppRoute.self) { route in
                            switch route {
                            case .playlist(let summary):
                                PlaylistDetailView(
                                    playlistId: summary.id,
                                    fallbackTitle: summary.name,
                                    app: app
                                )
                            case .album(let id):
                                AlbumDetailView(albumId: id, app: app)
                            case .artist(let id):
                                ArtistDetailView(artistId: id, app: app)
                            }
                        }
                }
            }
            .inspector(isPresented: Binding(
                get: { app.inspectorPresented },
                set: { app.inspectorPresented = $0 }
            )) {
                QueueInspectorView(app: app)
                    .inspectorColumnWidth(min: 250, ideal: 290, max: 360)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            PlayerBarView(app: app)
        }
    }

    private func playlistNoticeBanner(_ notice: PlaylistNotice) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text(notice.message)
                .font(.callout)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let title = notice.actionTitle {
                Button(title) {
                    openPlaylistFromNotice(notice)
                }
                .controlSize(.small)
                .accessibilityLabel("轻提示打开歌单")
            }
            Button {
                app.playlistManager.dismissNotice(serial: notice.serial)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("关闭歌单操作提示")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.gray.opacity(0.2)))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .frame(maxWidth: 440)
        .task(id: notice.serial) {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            app.playlistManager.dismissNotice(serial: notice.serial)
        }
    }

    private func openPlaylistFromNotice(_ notice: PlaylistNotice) {
        guard let pid = notice.playlistId else { return }
        if case .playlist(let current) = app.detailPath.last, current.id == pid {
            app.playlistManager.dismissNotice(serial: notice.serial)
            return
        }
        if let found = app.userPlaylists.first(where: { $0.id == pid }) {
            app.openPlaylist(found)
        } else {
            app.openPlaylist(PlaylistSummary(id: pid, name: notice.name, creatorUserId: app.sessionState.userId ?? 0))
        }
        app.playlistManager.dismissNotice(serial: notice.serial)
    }

    private var detailPathBinding: Binding<[AppRoute]> {
        Binding(
            get: { app.detailPath },
            set: { app.detailPath = $0 }
        )
    }

    @ViewBuilder
    private var sectionRootView: some View {
        switch app.sidebarSelection {
        case .home:
            HomeView(app: app)
        case .search:
            SearchView(app: app)
        case .library:
            LibraryView(app: app)
        case .liked:
            LikedSongsView(app: app)
        case .downloads:
            DownloadsView(app: app)
        case .audioMatch:
            AudioMatchView(app: app)
        }
    }

    private var sidebarAccountFooter: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                if app.sessionState.isValid, let avatar = app.sessionState.avatarUrl, !avatar.isEmpty {
                    CoverImageView(urlString: avatar, size: 30, cornerRadius: 15)
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.sessionState.nickname ?? (app.sessionState.stateName == "expired" ? "登录已失效" : "未登录"))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .foregroundStyle(app.sessionState.stateName == "expired" ? Color.orange : Color.primary)
                    Text(app.sessionState.isValid ? "已登录 · 点击查看资料" : (app.sessionState.stateName == "expired" ? "点击重新登录" : "点击登录网易云"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if app.sessionState.isValid {
                    Button("退出") {
                        app.logout()
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                if app.sessionState.isValid {
                    app.sidebarSelection = .library
                    app.detailPath.removeAll()
                } else {
                    app.loginSheetPresented = true
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var sessionExpiredBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("登录状态疑似失效：Cookie 已为你保留，可尝试重新验证或扫码登录。")
                .font(.callout)
            Spacer()
            Button("重新验证") {
                Task { await app.refreshSession(force: true) }
            }
            .controlSize(.small)
            Button("重新登录") {
                app.loginSheetPresented = true
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }
}
