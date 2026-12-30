import SwiftUI

/// 独立单实例工具窗口：承载歌单新建/编辑表单、添加选择器与写入结果核对。
/// 不阻塞主播放窗口；用户点关闭按钮只隐藏面板，不取消已提交或正在执行的后台写入。
struct PlaylistPanelWindowView: View {
    let app: AppModel
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        Group {
            if app.playlistManager.panel.visible {
                PlaylistPanelSheetView(app: app, isWindow: true)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 500, idealWidth: 560, minHeight: 440, idealHeight: 540)
        .onChange(of: app.playlistManager.panel.visible) { _, visible in
            if !visible {
                dismissWindow(id: "playlist-manager")
            }
        }
        .onDisappear {
            if app.playlistManager.panel.visible {
                app.playlistManager.close()
            }
        }
    }
}

/// 监听管理器 visible 状态并打开单实例工具窗口（重复 openWindow 只会聚焦已有窗口）。
struct PlaylistWindowPresenter: View {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: app.playlistManager.panel.visible) { _, visible in
                if visible { openWindow(id: "playlist-manager") }
            }
            .task {
                if app.playlistManager.panel.visible { openWindow(id: "playlist-manager") }
            }
    }
}
