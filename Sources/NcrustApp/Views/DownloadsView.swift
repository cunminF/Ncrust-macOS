import AppKit
import SwiftUI
import NcrustCore
import NcrustNetwork
import NcrustOffline

struct DownloadsView: View {
    let app: AppModel
    @State private var deleteTargetId: Int64?

    private var manager: DownloadManager { app.offline }

    private var effectiveDirectoryPath: String {
        if let custom = manager.settings.directoryPath, !custom.isEmpty {
            return custom
        }
        return AppPaths.defaultMusicDirectory.path
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("离线下载")
                            .font(.largeTitle.bold())
                        Spacer()
                    }

                    settingsCard
                    queueSection
                }
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 14)
            }

            Divider()

            completedSection
                .frame(maxHeight: .infinity)
                .padding(.horizontal, 12)
                .padding(.top, 4)
        }
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("下载目录", systemImage: "folder")
                    .font(.headline)
                Text(effectiveDirectoryPath)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button("更改…") {
                    chooseDirectory()
                }
                .accessibilityLabel("更改下载目录")
                Button("在 Finder 中打开") {
                    let dir = URL(fileURLWithPath: effectiveDirectoryPath, isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                }
                .accessibilityLabel("在 Finder 中打开下载目录")
            }

            HStack {
                Label("下载音质", systemImage: "waveform")
                    .font(.headline)
                Picker("下载音质", selection: Binding(
                    get: { manager.settings.qualityMode },
                    set: { manager.setQualityMode($0) }
                )) {
                    ForEach(DownloadQualityMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
                .horizontalRadioGroupLayout()
                .labelsHidden()
            }
            .accessibilityLabel("下载音质设置")

            Text("仅下载完整曲目（自动排除试听片段与 NCM 加密格式），落盘前校验文件头、字节数和时长。已下载歌曲播放时优先使用本地文件。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.gray.opacity(0.16)))
    }

    private var queueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("下载队列")
                    .font(.title3.bold())
                Text("\(manager.tasks.count)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                if !manager.tasks.isEmpty {
                    Button("全部暂停") { manager.pauseAll() }
                        .controlSize(.small)
                        .accessibilityLabel("全部暂停下载")
                    Button("全部继续") { manager.resumeAll() }
                        .controlSize(.small)
                        .accessibilityLabel("全部继续下载")
                    Button("重试失败") { manager.retryAllFailed() }
                        .controlSize(.small)
                        .accessibilityLabel("重试全部失败下载")
                }
            }

            if manager.tasks.isEmpty {
                Text("当前没有正在下载的任务。在任意歌曲右键菜单或播放页点击「下载」即可加入。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(manager.tasks) { task in
                        taskRow(task)
                    }
                }
            }
        }
    }

    private func taskRow(_ task: DownloadTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(task.song.name)")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text("\(task.song.artist.isEmpty ? "未知歌手" : task.song.artist) · \(task.song.albumName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()

                Text(statusText(for: task))
                    .font(.caption)
                    .foregroundStyle(task.status == .failed ? Color.red : Color.secondary)

                switch task.status {
                case .running, .queued, .waitingNetwork:
                    Button("暂停") { manager.pause(taskId: task.id) }
                        .controlSize(.small)
                        .accessibilityLabel("暂停下载 \(task.song.name)")
                case .paused:
                    Button("继续") { manager.resume(taskId: task.id) }
                        .controlSize(.small)
                        .accessibilityLabel("继续下载 \(task.song.name)")
                case .failed:
                    Button("重试") { manager.retry(taskId: task.id) }
                        .controlSize(.small)
                        .accessibilityLabel("重试下载 \(task.song.name)")
                }

                Button("取消") { manager.cancel(taskId: task.id) }
                    .controlSize(.small)
                    .accessibilityLabel("取消下载 \(task.song.name)")
            }

            if task.status == .running || task.status == .queued || task.status == .waitingNetwork {
                HStack(spacing: 10) {
                    if task.totalBytes > 0 {
                        ProgressView(value: min(1.0, task.progress))
                    } else {
                        ProgressView()
                            .controlSize(.small)
                        Spacer()
                    }
                    Text("\(ByteCountFormatter.string(fromByteCount: task.downloadedBytes, countStyle: .file))"
                        + (task.totalBytes > 0 ? " / \(ByteCountFormatter.string(fromByteCount: task.totalBytes, countStyle: .file))" : ""))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else if task.status == .failed, let detail = task.errorDetail, !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func statusText(for task: DownloadTask) -> String {
        switch task.status {
        case .queued: return "排队中"
        case .running: return task.totalBytes > 0 ? "下载中 \(Int(min(1, task.progress) * 100))%" : "下载中"
        case .paused: return "已暂停"
        case .waitingNetwork: return "等待网络"
        case .failed: return task.errorKind?.displayText ?? "失败"
        }
    }

    private var completedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("已下载（\(manager.completed.count)）")
                    .font(.title3.bold())
                    .padding(.leading, 12)
                Spacer()
                if !manager.completed.isEmpty {
                    Button("全部播放") {
                        playCompleted(from: manager.completed.first?.id)
                    }
                    .controlSize(.small)
                    .accessibilityLabel("播放全部已下载")
                    .padding(.trailing, 12)
                }
            }

            if manager.completed.isEmpty {
                ContentUnavailableView(
                    "还没有已下载的歌曲",
                    systemImage: "arrow.down.circle",
                    description: Text("下载完成后会保存在默认目录，断网也能直接播放。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(manager.completed) { entry in
                        HStack(spacing: 12) {
                            CoverImageView(
                                urlString: entry.song.coverUrl,
                                localOverride: entry.localCoverURL,
                                size: 40,
                                cornerRadius: 5
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.song.name)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text("\(entry.song.artist) · \(entry.fileName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(entry.ext.uppercased())
                                .font(.caption2.bold())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.12), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                            Text(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 76, alignment: .trailing)
                            Button("播放") {
                                playCompleted(from: entry.id)
                            }
                            .controlSize(.small)
                            .accessibilityLabel("播放本地歌曲 \(entry.song.name)")
                            Button("在 Finder 中显示") {
                                if let url = entry.localFileURL {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                            }
                            .controlSize(.small)
                            Button(role: .destructive) {
                                deleteTargetId = entry.id
                            } label: {
                                Image(systemName: "trash")
                            }
                            .controlSize(.small)
                            .accessibilityLabel("删除本地下载 \(entry.song.name)")
                        }
                        .padding(.vertical, 3)
                        .contextMenu {
                            Button("播放") { playCompleted(from: entry.id) }
                            Button("加入队列") { app.player.appendToQueue(song: entry.toSong()) }
                            Button("在 Finder 中显示") {
                                if let url = entry.localFileURL {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                }
                            }
                            Divider()
                            Button("删除本地文件", role: .destructive) {
                                deleteTargetId = entry.id
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .confirmationDialog("删除该下载文件？", isPresented: Binding(
                    get: { deleteTargetId != nil },
                    set: { if !$0 { deleteTargetId = nil } }
                )) {
                    Button("删除文件", role: .destructive) {
                        if let id = deleteTargetId {
                            manager.deleteDownloaded(songId: id)
                        }
                        deleteTargetId = nil
                    }
                    Button("取消", role: .cancel) { deleteTargetId = nil }
                } message: {
                    Text("仅从本机删除已下载的音频文件与封面，不影响云端歌单。")
                }
            }
        }
    }

    private func playCompleted(from startId: Int64?) {
        let songs = manager.completed.map { $0.toSong() }
        guard !songs.isEmpty else { return }
        app.player.replaceQueueAndPlay(
            songs: songs,
            startId: startId ?? songs.first?.id,
            sourceId: "downloads",
            sourceTitle: "离线下载"
        )
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择下载保存目录"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: effectiveDirectoryPath)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                manager.setDirectoryURL(url)
            }
        }
    }
}
