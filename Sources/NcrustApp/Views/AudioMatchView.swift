import SwiftUI
import NcrustCore
import NcrustAudioMatch

struct AudioMatchView: View {
    let app: AppModel
    @State private var showHelp = false

    private var model: AudioMatchSessionModel { app.audioMatch }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    Text("听歌识曲")
                        .font(.largeTitle.bold())
                    Spacer()
                    Button("使用说明") {
                        showHelp.toggle()
                    }
                    .controlSize(.small)
                }

                if showHelp {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("• 系统内录：直接采集 Mac 本机输出的音乐（浏览器、播放器，或 Ncrust 自己正在放的歌），需要「屏幕与系统录音」权限。")
                        Text("• 麦克风：像手机版一样对扬声器外放收音；录音前会自动暂停本机播放，录完立即恢复。")
                        Text("• 指纹与比对：在本机离线 WKWebView 中计算 WASM 音频指纹（原始录音不出本机），再请求网易云官方 audio/match 识别。")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                }

                controlCard
                statusArea
                resultsArea
            }
            .padding(24)
        }
        .onAppear {
            model.refreshPermissionStatus()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { break }
                model.refreshPermissionStatus()
            }
        }
    }

    private var controlCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Text("声音来源")
                    .font(.headline)
                    .frame(width: 64, alignment: .leading)
                Picker("声音来源", selection: Binding(
                    get: { model.sourceMode },
                    set: {
                        guard !model.isRunning else { return }
                        model.sourceMode = $0
                        model.statusMessage = nil
                        model.errorKind = nil
                        model.refreshPermissionStatus()
                    }
                )) {
                    Text("系统内录").tag(MatchSourceMode.systemAudio)
                    Text("麦克风外录").tag(MatchSourceMode.microphone)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 340)
                .disabled(model.isRunning)
                .accessibilityLabel("识曲音源选择")

                Text("时长")
                    .font(.headline)
                    .padding(.leading, 8)
                Picker("采集时长", selection: Binding(
                    get: { model.durationSeconds },
                    set: { model.durationSeconds = $0 }
                )) {
                    Text("3 秒").tag(3)
                    Text("6 秒").tag(6)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 130)
                .disabled(model.isRunning)
                .accessibilityLabel("识曲采样时长")
                Spacer()
            }

            if model.sourceMode == .systemAudio {
                HStack(spacing: 12) {
                    permissionBadge(ok: model.screenAuthorized, label: "屏幕与系统录音权限")
                    Spacer()
                    Toggle("排除 Ncrust 自身声音", isOn: Binding(
                        get: { model.excludeOwnAudio },
                        set: { model.excludeOwnAudio = $0 }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(model.isRunning)
                    .help("默认关闭：这样可以直接识别 Ncrust 自己正在播放的歌")
                    if !model.screenAuthorized {
                        Button("授权") {
                            Task { await model.requestCurrentPermission() }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("请求内录权限")
                    }
                    Button("系统设置") {
                        model.openPermissionSettings()
                    }
                    .controlSize(.small)
                    .accessibilityLabel("打开内录权限系统设置")
                }
                Text("开启「排除 Ncrust 自身声音」时只识别其他 App 播放的声音；关闭时可识别本机全部音乐（含本 App）。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 12) {
                    permissionBadge(ok: model.micAuthorized, label: "麦克风权限")
                    Spacer()
                    if !model.micAuthorized {
                        Button("授权麦克风") {
                            Task { await model.requestCurrentPermission() }
                        }
                        .controlSize(.small)
                        .accessibilityLabel("请求麦克风权限")
                    }
                    Button("系统设置") {
                        model.openPermissionSettings()
                    }
                    .controlSize(.small)
                    .accessibilityLabel("打开麦克风系统设置")
                }
                if !model.micHardwareAvailable {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.slash.circle.fill").foregroundStyle(.orange)
                        Text("当前系统未检测到麦克风输入设备（本机 Mac Studio 无内置麦克风）。可插入 USB 麦克风后自动识别，或直接使用「系统内录」。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } else {
                    Text("识别外放音箱或其他设备的声音；开始录音时会暂停本 App 播放，录完 \(model.durationSeconds) 秒后自动恢复。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            HStack(spacing: 16) {
                if model.isRunning {
                    Button("取消识别") {
                        model.cancelMatch()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityLabel("取消听歌识曲")

                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(model.phase?.label ?? "处理中…")
                            .font(.headline)
                    }
                } else {
                    Button {
                        model.startMatch(app: app)
                    } label: {
                        Label("开始识别", systemImage: "waveform.badge.magnifyingglass")
                            .font(.headline)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityLabel("开始听歌识曲")
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("输入电平")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("\(Int(min(1, max(0, model.inputLevel)) * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(1, max(0, model.inputLevel)))
                        .frame(width: 220)
                        .tint(model.inputLevel > 0.02 ? Color.green : Color.gray)
                        .accessibilityLabel("输入电平")
                }
                .padding(.leading, 12)

                Spacer()
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.gray.opacity(0.16)))
    }

    private func permissionBadge(ok: Bool, label: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(ok ? Color.green : Color.orange)
            Text("\(label)：\(ok ? "已授权" : "未授权")")
                .font(.callout)
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        if let message = model.statusMessage {
            HStack(spacing: 10) {
                Image(systemName: model.errorKind == nil ? "info.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(model.errorKind == nil ? Color.blue : Color.orange)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(12)
            .background(
                (model.errorKind == nil ? Color.blue : Color.orange).opacity(0.09),
                in: RoundedRectangle(cornerRadius: 8)
            )
        }
    }

    @ViewBuilder
    private var resultsArea: some View {
        if !model.results.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("识别结果（\(model.results.count)）")
                    .font(.title2.bold())

                ForEach(model.results) { item in
                    HStack(spacing: 14) {
                        CoverImageView(urlString: item.song.coverUrl, size: 60, cornerRadius: 8)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.song.name)
                                .font(.headline)
                                .lineLimit(1)
                            Text("\(item.song.artistsText)\(item.song.album?.name.map { " · \($0)" } ?? "")")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("匹配到原曲位置：\(formatDuration(item.startTimeMs))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()

                        Button("播放") {
                            app.player.playNow(song: item.song)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .accessibilityLabel("播放识曲结果 \(item.song.name)")

                        if item.startTimeMs > 0 {
                            Button("从 \(formatDuration(item.startTimeMs)) 播") {
                                app.player.playFromOffset(song: item.song, startTimeMs: item.startTimeMs)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityLabel("从匹配位置播放 \(item.song.name)")
                        }

                        Menu {
                            Button("下一首播放") { app.player.insertNext(song: item.song) }
                            Button("加入队列") { app.player.appendToQueue(song: item.song) }
                            Divider()
                            Button(app.isLiked(item.song.id) ? "取消收藏" : "收藏歌曲") {
                                app.setLike(song: item.song, like: !app.isLiked(item.song.id))
                            }
                            Button("查看歌手") {
                                if let aid = item.song.artists?.first(where: { $0.id != nil })?.id {
                                    app.openArtist(id: aid)
                                }
                            }
                            .disabled(item.song.artists?.contains(where: { $0.id != nil }) != true)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .frame(width: 30)
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.gray.opacity(0.12)))
                }
            }
        }
    }
}
