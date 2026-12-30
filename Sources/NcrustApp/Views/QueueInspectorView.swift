import SwiftUI
import NcrustCore

struct QueueInspectorView: View {
    let app: AppModel

    var body: some View {
        let player = app.player
        VStack(spacing: 0) {
            HStack {
                Text("播放队列")
                    .font(.headline)
                Text("\(player.queue.count) 首")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if app.settings.playlistManagementEnabled && app.sessionState.isValid && !player.queue.isEmpty {
                    Button {
                        app.openNewPlaylistSheet(initialSongIds: player.queue.map(\.id))
                    } label: {
                        Image(systemName: "text.badge.plus")
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .help("将当前播放队列另存为新歌单（不改变当前播放队列）")
                    .accessibilityLabel("将队列另存为歌单")
                }
                if !player.queue.isEmpty {
                    Button("清空") {
                        player.clearQueue()
                    }
                    .font(.caption)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            Divider()

            if player.queue.isEmpty {
                ContentUnavailableView("队列空空如也", systemImage: "list.bullet", description: Text("双击歌曲或右键「加入队列」开始播放"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(player.queue.enumerated()), id: \.offset) { index, song in
                        HStack(spacing: 8) {
                            if index == player.currentIndex {
                                Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                                    .foregroundStyle(Color.accentColor)
                                    .font(.system(size: 11))
                                    .frame(width: 16)
                            } else {
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16, alignment: .center)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .foregroundStyle(index == player.currentIndex ? Color.accentColor : Color.primary)
                                Text(song.artistsText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Text(formatDuration(song.durationMs))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            player.playFromQueue(index: index)
                        }
                        .contextMenu {
                            Button("播放此曲") {
                                player.playFromQueue(index: index)
                            }
                            Button("下一首播放") {
                                player.insertNext(song: song)
                            }
                            Button("从队列移除") {
                                player.removeFromQueue(at: index)
                            }
                            if !app.isLiked(song.id) {
                                Button("收藏") {
                                    app.setLike(song: song, like: true)
                                }
                            }
                        }
                        .listRowBackground(index == player.currentIndex ? Color.accentColor.opacity(0.10) : Color.clear)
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
        .frame(minWidth: 260, idealWidth: 290, maxWidth: 360)
    }
}
