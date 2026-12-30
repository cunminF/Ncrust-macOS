import SwiftUI
import NcrustCore

struct SearchView: View {
    let app: AppModel
    @FocusState private var searchFocused: Bool

    private let gridColumns = [GridItem(.adaptive(minimum: 160, maximum: 180), spacing: 18)]

    var body: some View {
        let search = app.search
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        TextField("搜索歌曲、歌手、专辑、歌单", text: Binding(
                            get: { search.keyword },
                            set: { search.keyword = $0 }
                        ))
                        .textFieldStyle(.plain)
                        .font(.title3)
                        .focused($searchFocused)
                        .onSubmit {
                            search.submitImmediate()
                        }
                        .accessibilityLabel("搜索输入框")
                        if !search.keyword.isEmpty {
                            Button {
                                search.keyword = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.gray.opacity(0.25)))

                    Button("搜索") {
                        search.submitImmediate()
                    }
                    .accessibilityLabel("执行搜索")

                    Button {
                        app.sidebarSelection = .audioMatch
                    } label: {
                        Label("听歌识曲", systemImage: "waveform.badge.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .help("无法通过文字找到的歌？用麦克风或系统内录识别")
                    .accessibilityLabel("听歌识曲入口")
                }

                Picker("搜索类型", selection: Binding(
                    get: { search.selectedType },
                    set: { search.selectedType = $0 }
                )) {
                    ForEach(SearchModel.types, id: \.value) { item in
                        Text(item.title).tag(item.value)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                .labelsHidden()
            }
            .padding(.horizontal, 24)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            contentBody
        }
        .onAppear {
            if search.keyword.isEmpty {
                searchFocused = true
            }
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        let search = app.search
        if search.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("最近搜索")
                            .font(.headline)
                        Spacer()
                        if !search.history.isEmpty {
                            Button("清空") {
                                search.clearHistory()
                            }
                            .font(.caption)
                        }
                    }
                    if search.history.isEmpty {
                        Text("输入关键词开始搜索；支持单曲、专辑、歌手、歌单四类。")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        FlowLayoutLikeWrap(items: search.history) { item in
                            Button {
                                search.searchHistoryItem(item)
                            } label: {
                                Text(item)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.accentColor.opacity(0.10), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if search.isSearching && !search.hasSearchedOnce {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在搜索…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = search.errorText, !search.hasSearchedOnce {
            ContentUnavailableView("搜索失败", systemImage: "exclamationmark.triangle", description: Text(error))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            resultView
        }
    }

    @ViewBuilder
    private var resultView: some View {
        let search = app.search
        switch search.selectedType {
        case 1:
            VStack(spacing: 0) {
                resultSummaryBar(count: search.results.songs.count, unit: "首单曲")
                SongTableView(
                    songs: search.results.songs,
                    contextSongs: search.results.songs,
                    sourceId: "search",
                    sourceTitle: "搜索：\(search.keyword)",
                    app: app,
                    showsAlbumColumn: true,
                    emptyMessage: "未找到相关单曲"
                )
            }
        case 10:
            ScrollView {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20) {
                    ForEach(search.results.albums) { album in
                        AlbumCardView(item: album, onOpen: { app.openAlbum(id: album.id) })
                    }
                }
                .padding(24)
            }
            .overlay {
                if search.results.albums.isEmpty {
                    ContentUnavailableView("未找到相关专辑", systemImage: "square.stack")
                }
            }
        case 100:
            ScrollView {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20) {
                    ForEach(search.results.artists) { artist in
                        VStack(spacing: 10) {
                            CoverImageView(urlString: artist.picUrl, size: 140, cornerRadius: 70)
                            Text(artist.name)
                                .font(.headline)
                                .lineLimit(1)
                            if let count = artist.musicSize {
                                Text("\(count) 首歌曲")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 160)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            app.openArtist(id: artist.id)
                        }
                        .contextMenu {
                            Button("打开歌手主页") { app.openArtist(id: artist.id) }
                        }
                    }
                }
                .padding(24)
            }
            .overlay {
                if search.results.artists.isEmpty {
                    ContentUnavailableView("未找到相关歌手", systemImage: "person.2")
                }
            }
        default:
            ScrollView {
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 20) {
                    ForEach(search.results.playlists) { item in
                        PlaylistCardView(item: item, onOpen: { app.openPlaylist(item) }, app: app)
                    }
                }
                .padding(24)
            }
            .overlay {
                if search.results.playlists.isEmpty {
                    ContentUnavailableView("未找到相关歌单", systemImage: "music.note.list")
                }
            }
        }
    }

    private func resultSummaryBar(count: Int, unit: String) -> some View {
        HStack {
            Text("找到 \(count) \(unit)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if app.search.isSearching {
                ProgressView().controlSize(.mini).padding(.leading, 4)
            }
            Spacer()
            Button("播放前 10 首") {
                let list = Array(app.search.results.songs.prefix(10))
                app.player.replaceQueueAndPlay(songs: list, startIndex: 0, sourceId: "search", sourceTitle: "搜索")
            }
            .controlSize(.small)
            .disabled(app.search.results.songs.isEmpty)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 8)
    }
}

/// 简易流式标签排布（避免额外依赖）。
struct FlowLayoutLikeWrap<Item: Hashable, Content: View>: View {
    let items: [Item]
    let content: (Item) -> Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 80, maximum: 240), alignment: .leading)], alignment: .leading, spacing: 10) {
            ForEach(items, id: \.self) { item in
                HStack {
                    content(item)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}
