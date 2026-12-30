import AppKit
import SwiftUI
import NcrustNetwork

struct SettingsView: View {
    let app: AppModel
    @State private var cacheClearedNotice = false

    var body: some View {
        Form {
            Section("播放") {
                Picker("默认播放音质", selection: Binding(
                    get: { app.settings.qualityIndex },
                    set: { app.settings.qualityIndex = $0 }
                )) {
                    ForEach(0..<7, id: \.self) { idx in
                        Text(qualityDisplayName(forIndex: idx)).tag(idx)
                    }
                }
                .accessibilityLabel("默认播放音质")

                Toggle("允许播放 VIP 试听片段", isOn: Binding(
                    get: { app.settings.trialPlaybackEnabled },
                    set: { app.settings.trialPlaybackEnabled = $0 }
                ))
                Text("关闭后，非会员账号遇到 VIP 歌曲会自动跳到下一首完整曲目。试听片段不会计入听歌排行上报。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("无缝衔接预载下一首（实验性）", isOn: Binding(
                    get: { app.settings.gaplessPlayback },
                    set: { app.settings.gaplessPlayback = $0 }
                ))
                Text("默认关闭。开启后仅在列表循环或顺序播放模式下，于最后 60 秒窗口内预载下一首。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("歌词") {
                Toggle("显示翻译歌词", isOn: Binding(
                    get: { app.settings.showLyricsTranslation },
                    set: { app.settings.showLyricsTranslation = $0 }
                ))
            }

            Section("红心同步") {
                LabeledContent("待同步红心", value: "\(app.pendingLikes.count) 首")
                HStack(spacing: 10) {
                    Button("重试待同步红心") {
                        app.retryPendingLikes()
                    }
                    .disabled(app.likeSyncBusy || app.pendingLikes.isEmpty)
                    .accessibilityLabel("重试全部待同步红心")
                    if app.likeSyncBusy {
                        ProgressView().controlSize(.small)
                    }
                }
                if let issue = app.lastLikeSyncIssue {
                    Text(issue)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Text("红心只通过 xeapi 新通道写入（checkToken 同时进加密体与请求头），读回红心歌单一致才算确认。取消红心即发送 like=false 从「我喜欢的音乐」移除。失败只保留期望方向与待同步记录，绝不回退老通道或自动重放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("歌单管理（实验）") {
                Toggle("启用歌单管理", isOn: Binding(
                    get: { app.settings.playlistManagementEnabled },
                    set: { app.settings.playlistManagementEnabled = $0 }
                ))
                .accessibilityLabel("启用歌单管理实验开关")

                Text("遵循上游约定，新装默认关闭。开启后可新建歌单、编辑名称/简介/公开私密、添加与移除曲目、保存云端顺序、单个或批量删除本人普通歌单、收藏他人歌单、歌曲右键「添加到歌单」和队列另存为歌单。所有写入绑定当前登录代数，写前校验归属与完整快照，删除与排序前自动落盘 0600 备份，写后读回确认；结果未知只重新读取，绝不自动重放。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("本地与缓存") {
                LabeledContent("配置与索引目录") {
                    Button("在 Finder 中打开") {
                        NSWorkspace.shared.open(AppPaths.supportDirectory)
                    }
                    .controlSize(.small)
                }
                Text(AppPaths.supportDirectory.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)

                HStack {
                    Button("清除详情内存缓存") {
                        DetailMemoryCache.shared.invalidateAll()
                        cacheClearedNotice = true
                    }
                    if cacheClearedNotice {
                        Text("已清除")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
            }

            Section("关于") {
                LabeledContent("版本", value: "macOS 0.1.0（基于 Ncrust 1.5.0 定制移植）")
                LabeledContent("离线缓存上限", value: "歌词最多缓存 200 首")
                Text("本客户端为原生 SwiftUI 版本，内嵌原定制版听歌识曲 WASM 模块与离线下载规则，不包含应用内自更新功能。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .padding(8)
    }
}
