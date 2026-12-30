import SwiftUI

@main
struct NcrustMacApp: App {
    @State private var appModel: AppModel

    init() {
        let model = MainActor.assumeIsolated { AppModel() }
        MainActor.assumeIsolated {
            model.search.configure(client: model.client, persistence: model.persistence)
        }
        _appModel = State(initialValue: model)
    }

    var body: some Scene {
        WindowGroup("Ncrust", id: "main") {
            RootView(app: appModel)
                .frame(minWidth: 1040, minHeight: 700)
                .task {
                    appModel.bootstrap()
                }
        }
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandMenu("播放") {
                Button(appModel.player.isPlaying ? "暂停" : "播放") {
                    appModel.player.togglePlayPause()
                }
                .keyboardShortcut("p", modifiers: .command)
                .disabled(appModel.player.queue.isEmpty)

                Button("上一首") {
                    appModel.player.playPrevious()
                }
                .keyboardShortcut(.leftArrow, modifiers: .command)
                .disabled(appModel.player.queue.isEmpty || !appModel.player.canGoPrevious)

                Button("下一首") {
                    appModel.player.playNext(natural: false)
                }
                .keyboardShortcut(.rightArrow, modifiers: .command)
                .disabled(appModel.player.queue.isEmpty)

                Divider()

                Button("增大音量") {
                    appModel.player.volume = min(1.0, appModel.player.volume + 0.05)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)

                Button("减小音量") {
                    appModel.player.volume = max(0.0, appModel.player.volume - 0.05)
                }
                .keyboardShortcut(.downArrow, modifiers: .command)

                Divider()

                Button(appModel.playerExpanded ? "收起单曲播放" : "展开单曲播放") {
                    appModel.playerExpanded.toggle()
                }
                .keyboardShortcut("l", modifiers: .command)

                Button("切换队列侧栏") {
                    appModel.inspectorPresented.toggle()
                }
                .keyboardShortcut("j", modifiers: [.command, .shift])

                Divider()

                Button("听歌识曲") {
                    appModel.sidebarSelection = .audioMatch
                    appModel.detailPath.removeAll()
                }
                .keyboardShortcut("s", modifiers: [.command, .shift])

                Button("离线下载") {
                    appModel.sidebarSelection = .downloads
                    appModel.detailPath.removeAll()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])

                Divider()

                Button(appModel.player.currentSong.map { appModel.isLiked($0.id) ? "取消当前歌曲红心" : "红心当前歌曲" } ?? "红心当前歌曲") {
                    if let song = appModel.player.currentSong {
                        appModel.toggleLike(song: song)
                    }
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(appModel.player.currentSong == nil)
            }
        }

        Window("歌单管理", id: "playlist-manager") {
            PlaylistPanelWindowView(app: appModel)
        }
        .defaultSize(width: 560, height: 540)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView(app: appModel)
        }
    }
}
