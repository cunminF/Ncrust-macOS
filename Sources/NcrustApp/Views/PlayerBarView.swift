import SwiftUI
import NcrustCore

struct PlayerBarView: View {
    let app: AppModel
    @State private var isScrubbing = false
    @State private var scrubMs: Double = 0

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
        let player = app.player
        let duration = max(Double(player.durationMs), 1)

        HStack(spacing: 16) {
            // 左侧：封面与歌曲信息
            HStack(spacing: 10) {
                Button {
                    app.playerExpanded = true
                } label: {
                    Color.clear
                        .frame(width: 46, height: 46)
                        .background(
                            GeometryReader { geo in
                                Color.clear.preference(
                                    key: CoverSlotFrameKey.self,
                                    value: ["mini": geo.frame(in: .named("ncrustWindowSpace"))]
                                )
                            }
                        )
                }
                .buttonStyle(.plain)
                .help("在原窗口内展开单曲播放界面")
                .accessibilityLabel("展开播放器")
                .disabled(player.currentSong == nil)

                VStack(alignment: .leading, spacing: 3) {
                    Text(player.currentSong?.name ?? "未在播放")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 5) {
                        Text(player.currentSong?.artistsText ?? (player.currentSong == nil ? "选择歌曲开始播放" : ""))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if player.isTrial {
                            Text("试听")
                                .font(.caption2)
                                .padding(.horizontal, 4)
                                .background(Color.orange.opacity(0.2), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                }
                .frame(minWidth: 100, idealWidth: 170, maxWidth: 220, alignment: .leading)

                if let song = player.currentSong {
                    SongHeartButton(
                        app: app,
                        song: song,
                        iconSize: 15,
                        customAccessibilityLabel: app.isLiked(song.id) ? "播放栏取消红心" : "播放栏点红心"
                    )
                    .padding(.leading, 2)
                }
            }
            .frame(width: 286, alignment: .leading)

            // 中间：控制按钮 + 进度条
            VStack(spacing: 4) {
                HStack(spacing: 18) {
                    Button {
                        player.cycleUserMode()
                    } label: {
                        Image(systemName: modeIcon)
                            .font(.system(size: 14))
                            .foregroundStyle(player.mode == .cycle ? Color.secondary : Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .help("播放模式：\(player.modeDisplayName(player.mode))（点击切换）")
                    .accessibilityLabel("播放模式：\(player.modeDisplayName(player.mode))")

                    Button {
                        player.playPrevious()
                    } label: {
                        Image(systemName: "backward.fill")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(.plain)
                    .disabled(player.queue.isEmpty || !player.canGoPrevious)
                    .accessibilityLabel("上一首")
                    .help("上一首")

                    Button {
                        player.togglePlayPause()
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color.accentColor.opacity(player.isBuffering ? 0.6 : 1.0))
                                .frame(width: 34, height: 34)
                            if player.isBuffering {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            } else {
                                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(player.queue.isEmpty)
                    .accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                    .help(player.isPlaying ? "暂停" : "播放")

                    Button {
                        player.playNext(natural: false)
                    } label: {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(.plain)
                    .disabled(player.queue.isEmpty)
                    .accessibilityLabel("下一首")
                    .help("下一首")

                    Button {
                        if player.mode == .infinity, !player.fmMode {
                            player.setMode(.cycle)
                            player.showNotice("已关闭无限播放，恢复列表循环")
                        } else {
                            player.enableInfinityMode()
                        }
                    } label: {
                        Image(systemName: "infinity")
                            .font(.system(size: 15))
                            .foregroundStyle(player.mode == .infinity && !player.fmMode ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("无限播放：队列播完后按相似歌曲自动续播")
                    .accessibilityLabel("无限播放")
                }

                HStack(spacing: 8) {
                    Text(formatDuration(Int64(isScrubbing ? scrubMs : Double(player.positionMs))))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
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
                    Text(formatDuration(player.durationMs))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity)

            // 右侧：音质、歌词、音量、队列
            HStack(spacing: 12) {
                if let badge = player.qualityBadgeText {
                    Text(badge)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(Color.accentColor)
                }

                Button {
                    app.playerExpanded = true
                } label: {
                    Image(systemName: "text.quote")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.secondary)
                }
                .buttonStyle(.plain)
                .help("在原窗口内展开单曲播放界面")
                .accessibilityLabel("展开歌词与播放器")

                HStack(spacing: 4) {
                    Image(systemName: player.volume <= 0.001 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Slider(
                        value: Binding(
                            get: { player.volume },
                            set: { player.volume = $0 }
                        ),
                        in: 0...1
                    )
                    .frame(width: 78)
                    .accessibilityLabel("音量")
                }

                Button {
                    app.inspectorPresented.toggle()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 14))
                        .foregroundStyle(app.inspectorPresented ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("显示/隐藏播放队列")
                .accessibilityLabel("播放队列")
            }
            .frame(width: 245, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) {
            Divider()
        }
        .overlay(alignment: .topTrailing) {
            if let notice = player.noticeMessage {
                Text(notice)
                    .font(.callout)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .shadow(radius: 4, y: 2)
                    .padding(.trailing, 20)
                    .offset(y: -56)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: player.noticeMessage)
    }
}
