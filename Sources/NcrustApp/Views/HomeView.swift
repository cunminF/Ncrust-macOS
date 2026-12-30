import SwiftUI
import NcrustCore

struct HomeView: View {
    let app: AppModel
    @State private var showAllNewSongs = false

    private let playlistColumns = [GridItem(.adaptive(minimum: 160, maximum: 180), spacing: 18)]
    private let albumColumns = [GridItem(.adaptive(minimum: 160, maximum: 180), spacing: 18)]

    var body: some View {
        let home = app.home
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack {
                    Text("发现音乐")
                        .font(.largeTitle.bold())
                    Spacer()
                    if home.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 6)
                    }
                    Button("刷新") {
                        Task { await app.home.load(app: app, force: true) }
                    }
                    .disabled(home.isLoading)
                    .accessibilityLabel("刷新首页")
                }

                if !app.sessionState.isValid {
                    HStack(spacing: 14) {
                        Image(systemName: "person.crop.circle.badge.exclamationmark")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(app.sessionState.stateName == "expired" ? "登录已失效" : "登录后解锁完整体验")
                                .font(.headline)
                            Text("登录后可获取每日推荐、推荐歌单（含私人雷达）、私人 FM 与你的收藏歌单。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("登录账号") {
                            app.loginSheetPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("去登录")
                    }
                    .padding(16)
                    .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
                }

                if app.sessionState.isValid {
                    HStack(spacing: 16) {
                        actionCard(
                            title: "每日推荐",
                            subtitle: app.home.dailySongs.isEmpty ? "根据你的口味每日更新" : "今日推荐 \(app.home.dailySongs.count) 首",
                            icon: "calendar",
                            color: .red,
                            buttonTitle: "播放",
                            onTap: {
                                guard !app.home.dailySongs.isEmpty else { return }
                                app.player.replaceQueueAndPlay(
                                    songs: app.home.dailySongs,
                                    startIndex: 0,
                                    sourceId: "daily",
                                    sourceTitle: "每日推荐"
                                )
                            },
                            secondaryAction: nil
                        )
                        actionCard(
                            title: "私人 FM",
                            subtitle: "无限电台，听见惊喜",
                            icon: "radio",
                            color: .blue,
                            buttonTitle: "开启 FM",
                            onTap: {
                                app.player.startPersonalFM()
                            },
                            secondaryAction: nil
                        )
                        if let radar = home.recommendPlaylists.first(where: { $0.name == "私人雷达" }) {
                            actionCard(
                                title: "私人雷达",
                                subtitle: "\(radar.trackCount) 首 · 你的专属歌单",
                                icon: "dot.radiowaves.left.and.right",
                                color: .purple,
                                buttonTitle: "打开",
                                onTap: {
                                    app.openPlaylist(radar)
                                },
                                secondaryAction: nil
                            )
                        }
                    }
                }

                if !home.recommendPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("推荐歌单")
                            .font(.title2.bold())
                        LazyVGrid(columns: playlistColumns, alignment: .leading, spacing: 18) {
                            ForEach(home.recommendPlaylists) { item in
                                PlaylistCardView(
                                    item: item,
                                    onOpen: { app.openPlaylist(item) },
                                    onPlayAll: {
                                        playPlaylistById(item.id, title: item.name)
                                    },
                                    app: app
                                )
                            }
                        }
                    }
                }

                if !home.newSongs.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("新歌速递")
                                .font(.title2.bold())
                            Spacer()
                            Button("播放全部") {
                                app.player.replaceQueueAndPlay(
                                    songs: home.newSongs,
                                    startIndex: 0,
                                    sourceId: "new-songs",
                                    sourceTitle: "新歌速递"
                                )
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(showAllNewSongs ? "收起" : "查看全部（\(home.newSongs.count) 首）") {
                                showAllNewSongs.toggle()
                            }
                            .font(.callout)
                        }
                        SongTableView(
                            songs: showAllNewSongs ? home.newSongs : Array(home.newSongs.prefix(10)),
                            contextSongs: home.newSongs,
                            sourceId: "new-songs",
                            sourceTitle: "新歌速递",
                            app: app,
                            showsAlbumColumn: true
                        )
                        .frame(minHeight: showAllNewSongs ? min(CGFloat(home.newSongs.count) * 52 + 40, 900) : 540)
                    }
                }

                if !home.newAlbums.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("新碟上架")
                            .font(.title2.bold())
                        LazyVGrid(columns: albumColumns, alignment: .leading, spacing: 18) {
                            ForEach(home.newAlbums) { album in
                                AlbumCardView(item: album, onOpen: { app.openAlbum(id: album.id) })
                            }
                        }
                    }
                }

                if let err = home.errorText {
                    Text(err)
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
            }
            .padding(24)
        }
        .task {
            app.home.loadIfNeeded(app: app)
        }
        .onChange(of: app.sessionState.isValid) { oldValue, newValue in
            if oldValue != newValue {
                Task { await app.home.load(app: app, force: true) }
            }
        }
    }

    private func actionCard(
        title: String,
        subtitle: String,
        icon: String,
        color: Color,
        buttonTitle: String,
        onTap: @escaping () -> Void,
        secondaryAction: (() -> Void)?
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(color.opacity(0.14))
                    .frame(width: 48, height: 48)
                Image(systemName: icon)
                    .font(.system(size: 22))
                    .foregroundStyle(color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(buttonTitle, action: onTap)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityLabel("\(title) \(buttonTitle)")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.gray.opacity(0.12)))
    }

    private func playPlaylistById(_ playlistId: Int64, title: String) {
        Task {
            if let detail = try? await app.client.getPlaylistDetail(playlistId: playlistId) {
                if detail.songs.isEmpty {
                    app.player.showNotice("歌单暂无可播放曲目")
                } else {
                    app.player.replaceQueueAndPlay(
                        songs: detail.songs,
                        startIndex: 0,
                        sourceId: "\(playlistId)",
                        sourceTitle: title
                    )
                }
            } else {
                app.player.showNotice("歌单加载失败")
            }
        }
    }
}
