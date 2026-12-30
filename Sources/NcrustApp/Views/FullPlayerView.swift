import SwiftUI
import NcrustCore

/// 原窗口内展开的单曲播放器（始终挂载，收起时只做 GPU 位移与跳过位置流订阅，不弹窗）。
/// 大封面槽位只留透明占位，真正的封面图由 RootView 的单张共享封面连续位移缩放绘制。
struct FullPlayerView: View, Equatable {
    let app: AppModel
    let isCollapsedForLayout: Bool

    init(app: AppModel, isCollapsedForLayout: Bool = false) {
        self.app = app
        self.isCollapsedForLayout = isCollapsedForLayout
    }

    static func == (lhs: FullPlayerView, rhs: FullPlayerView) -> Bool {
        lhs.app === rhs.app && lhs.isCollapsedForLayout == rhs.isCollapsedForLayout
    }

    @State private var isScrubbing = false
    @State private var scrubMs: Double = 0
    @State private var showInlineQueue = false

    private var modeIcon: String {
        switch app.player.mode {
        case .cycle: return "repeat"
        case .single: return "repeat.1"
        case .shuffle: return "shuffle"
        case .line: return "arrow.right.to.line"
        case .infinity: return "infinity"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    collapse()
                } label: {
                    Label("收起", systemImage: "chevron.down")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [])
                .help("收起播放页（Esc）")
                .accessibilityLabel("收起播放页")

                Spacer()

                if !isCollapsedForLayout, !app.player.sourceTitle.isEmpty {
                    Text("正在播放 · \(app.player.sourceTitle)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if !isCollapsedForLayout {
                    Button {
                        app.settings.showLyricsTranslation.toggle()
                    } label: {
                        Label("译文", systemImage: app.settings.showLyricsTranslation ? "checkmark.circle.fill" : "circle")
                            .font(.callout)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(app.settings.showLyricsTranslation ? Color.accentColor : Color.secondary)
                    .help("显示/隐藏歌词翻译")
                    .accessibilityLabel("切换歌词翻译")

                    Button {
                        showInlineQueue.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .foregroundStyle(showInlineQueue ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("展开/收起播放内队列")
                    .accessibilityLabel("播放内队列开关")
                }
            }
            .padding(.horizontal, 24)
            .frame(height: 52)
            .background(Color(nsColor: .windowBackgroundColor))

            Divider()

            HStack(spacing: 0) {
                leftColumn(song: isCollapsedForLayout ? nil : app.player.currentSong)
                    .frame(width: 320)
                    .padding(.leading, 36)
                    .padding(.trailing, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 12)

                Divider()

                if isCollapsedForLayout {
                    Color.clear
                } else {
                    lyricsPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, 24)
                        .padding(.top, 20)
                        .padding(.bottom, 12)
                }

                if showInlineQueue && !isCollapsedForLayout {
                    Divider()
                    inlineQueuePane
                        .frame(width: 290)
                }
            }

            Divider()

            if isCollapsedForLayout {
                Color.clear.frame(height: 96)
            } else {
                bottomTransportBar
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .coordinateSpace(name: "fullPlayerLocalSpace")
        .onExitCommand {
            collapse()
        }
    }

    private func collapse() {
        app.playerExpanded = false
    }

    @ViewBuilder
    private func leftColumn(song: Song?) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            // 大封面占位槽：实测本地坐标通过 preference 上报给共享封面
            Color.clear
                .frame(width: 280, height: 280)
                .frame(maxWidth: .infinity)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: CoverSlotFrameKey.self,
                            value: ["bigLocal": geo.frame(in: .named("fullPlayerLocalSpace"))]
                        )
                    }
                )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(song?.name ?? " ")
                        .font(.title2.bold())
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if let song {
                        Button {
                            app.toggleLike(song: song)
                        } label: {
                            Image(systemName: app.isLiked(song.id) ? "heart.fill" : "heart")
                                .font(.title3)
                                .foregroundStyle(app.isLiked(song.id) ? Color.pink : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(app.isLiked(song.id) ? "取消红心（从「我喜欢的音乐」移除）" : "点红心（加入「我喜欢的音乐」）")
                        .accessibilityLabel(app.isLiked(song.id) ? "单曲页取消红心 \(song.name)" : "单曲页红心 \(song.name)")
                    }
                }

                if let artistName = song?.artistsText, !artistName.isEmpty {
                    if let artistId = song?.artists?.first(where: { $0.id != nil })?.id {
                        Button(artistName) {
                            collapse()
                            app.detailPath = [.artist(artistId)]
                        }
                        .buttonStyle(.link)
                        .font(.title3)
                        .lineLimit(1)
                    } else {
                        Text(artistName)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                if let album = song?.album, let albumName = album.name, !albumName.isEmpty {
                    if let albumId = album.id, albumId > 0 {
                        Button(albumName) {
                            collapse()
                            app.detailPath = [.album(albumId)]
                        }
                        .buttonStyle(.link)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    } else {
                        Text(albumName)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(minHeight: 88, alignment: .topLeading)

            HStack(spacing: 8) {
                if !isCollapsedForLayout {
                    if app.player.isTrial {
                        Text("试听片段")
                            .font(.caption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    if let badge = app.player.qualityBadgeText {
                        Text(badge)
                            .font(.caption)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                    }

                    Menu {
                        ForEach(0..<7, id: \.self) { idx in
                            Button {
                                app.player.changePreferredQuality(idx)
                            } label: {
                                HStack {
                                    Text(qualityDisplayName(forIndex: idx))
                                    if app.settings.qualityIndex == idx {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Label("音质", systemImage: "waveform")
                            .font(.caption)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("切换音质档位（立即按当前位置重新取流）")
                    .accessibilityLabel("切换播放音质")

                    Spacer(minLength: 4)

                    Button {
                        if let song { app.requestDownload(songs: [song]) }
                    } label: {
                        Label("下载", systemImage: "arrow.down.circle")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("下载当前歌曲")
                }
            }
            .frame(minHeight: 28, alignment: .leading)

            Spacer(minLength: 0)
        }
    }

    private var lyricsPane: some View {
        let player = app.player
        return Group {
            if player.lyrics.isEmpty {
                ContentUnavailableView(
                    "暂无歌词",
                    systemImage: "text.quote",
                    description: Text("这首歌可能是纯音乐，或歌词尚未加载。")
                )
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            ForEach(Array(player.lyrics.enumerated()), id: \.offset) { index, line in
                                let active = index == player.activeLyricIndex
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(line.text)
                                        .font(.system(size: active ? 23 : 18, weight: active ? .bold : .regular))
                                        .foregroundStyle(active ? Color.accentColor : Color.secondary.opacity(0.85))
                                        .multilineTextAlignment(.leading)
                                    if app.settings.showLyricsTranslation, !line.translation.isEmpty {
                                        Text(line.translation)
                                            .font(.system(size: active ? 15 : 14))
                                            .foregroundStyle(active ? Color.accentColor.opacity(0.82) : Color.secondary.opacity(0.7))
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 10)
                                .background(active ? Color.accentColor.opacity(0.08) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    player.seek(toMs: line.timeMs)
                                }
                            }
                        }
                        .padding(.vertical, 200)
                        .padding(.horizontal, 8)
                    }
                    .onChange(of: player.activeLyricIndex) { _, newIndex in
                        guard let idx = newIndex else { return }
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo(idx, anchor: .center)
                        }
                    }
                    .onAppear {
                        if let idx = player.activeLyricIndex {
                            proxy.scrollTo(idx, anchor: .center)
                        }
                    }
                }
            }
        }
    }

    private var inlineQueuePane: some View {
        let player = app.player
        return VStack(spacing: 0) {
            HStack {
                Text("播放队列")
                    .font(.headline)
                Text("\(player.queue.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
            Divider()
            List {
                ForEach(Array(player.queue.enumerated()), id: \.offset) { index, item in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                                .font(.callout)
                                .lineLimit(1)
                                .foregroundStyle(index == player.currentIndex ? Color.accentColor : Color.primary)
                            Text(item.artistsText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if index == player.currentIndex {
                            Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        player.playFromQueue(index: index)
                    }
                    .contextMenu {
                        Button("播放此曲") { player.playFromQueue(index: index) }
                        Button("下一首播放") { player.insertNext(song: item) }
                        Button("从队列移除") { player.removeFromQueue(at: index) }
                    }
                }
                .onDelete { offsets in
                    for idx in offsets.sorted(by: >) {
                        player.removeFromQueue(at: idx)
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private var bottomTransportBar: some View {
        let player = app.player
        let duration = max(Double(player.durationMs), 1)
        return VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text(formatDuration(Int64(isScrubbing ? scrubMs : Double(player.positionMs))))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)
                Slider(
                    value: Binding(
                        get: { isScrubbing ? scrubMs : min(Double(player.positionMs), duration) },
                        set: { scrubMs = $0 }
                    ),
                    in: 0...duration,
                    onEditingChanged: { editing in
                        if editing {
                            scrubMs = Double(player.positionMs)
                            isScrubbing = true
                        } else {
                            player.seek(toMs: Int64(scrubMs))
                            isScrubbing = false
                        }
                    }
                )
                .disabled(player.currentSong == nil || player.durationMs <= 0)
                .accessibilityLabel("播放进度")
                Text(formatDuration(player.durationMs))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
            }

            HStack(spacing: 22) {
                Spacer()

                Button {
                    player.cycleUserMode()
                } label: {
                    Image(systemName: modeIcon)
                        .font(.system(size: 15))
                        .foregroundStyle(player.mode == .cycle ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("播放模式：\(player.modeDisplayName(player.mode))")
                .help("点击切换播放模式")

                Button {
                    player.playPrevious()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 20))
                }
                .buttonStyle(.plain)
                .disabled(player.queue.isEmpty || !player.canGoPrevious)
                .accessibilityLabel("上一首")

                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 42, height: 42)
                        if player.isBuffering {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        } else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(player.queue.isEmpty)
                .accessibilityLabel(player.isPlaying ? "暂停" : "播放")

                Button {
                    player.playNext(natural: false)
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 20))
                }
                .buttonStyle(.plain)
                .disabled(player.queue.isEmpty)
                .accessibilityLabel("下一首")

                Button {
                    if player.mode == .infinity && !player.fmMode {
                        player.setMode(.cycle)
                    } else {
                        player.enableInfinityMode()
                    }
                } label: {
                    Image(systemName: "infinity")
                        .font(.system(size: 17))
                        .foregroundStyle(player.mode == .infinity && !player.fmMode ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("无限播放续歌")
                .accessibilityLabel("无限播放")

                HStack(spacing: 6) {
                    Image(systemName: player.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { player.volume },
                            set: { player.volume = $0 }
                        ),
                        in: 0...1
                    )
                    .frame(width: 100)
                    .accessibilityLabel("音量")
                }
                .padding(.leading, 16)

                Spacer()
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 12)
        .frame(height: 96)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
