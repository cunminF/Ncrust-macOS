import Foundation
import NcrustCore
import NcrustPlaylist

struct PlaylistConfirmPrompt: Identifiable {
    enum Kind {
        case deleteSingle(Int64, String)
        case deleteMultiple([Int64])
        case removeTracks(playlistId: Int64, songIds: [Int64])
        case reorder(playlistId: Int64, orderedIds: [Int64], playlistName: String)
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let message: String
    let confirmTitle: String
    let isDestructive: Bool
}

extension AppModel {
    var canUsePlaylistManagement: Bool {
        settings.playlistManagementEnabled && sessionState.isValid
    }

    func requestPlaylistConfirm(_ prompt: PlaylistConfirmPrompt) {
        playlistConfirm = prompt
    }

    func executePlaylistConfirm(_ prompt: PlaylistConfirmPrompt) {
        playlistConfirm = nil
        switch prompt.kind {
        case .deleteSingle(let id, _):
            playlistManager.perform(PlaylistPanelRequest(mode: .delete, playlistId: id))
        case .deleteMultiple(let ids):
            playlistManager.deletePlaylists(ids: ids)
        case .removeTracks(let playlistId, let songIds):
            playlistManager.perform(PlaylistPanelRequest(mode: .remove, songIds: songIds, playlistId: playlistId))
        case .reorder(let playlistId, let orderedIds, _):
            playlistManager.perform(PlaylistPanelRequest(mode: .reorder, songIds: orderedIds, playlistId: playlistId))
        }
    }

    func openNewPlaylistSheet(initialSongIds: [Int64] = []) {
        guard sessionState.isValid else {
            loginSheetPresented = true
            return
        }
        var seen = Set<Int64>()
        let unique = initialSongIds.filter { $0 > 0 && seen.insert($0).inserted }
        playlistManager.open(PlaylistPanelRequest(mode: .create, songIds: unique, playlistId: 0))
    }

    func openEditPlaylistSheet(playlistId: Int64) {
        playlistManager.open(PlaylistPanelRequest(mode: .edit, playlistId: playlistId))
    }

    func openAddToPlaylistPicker(songIds: [Int64], sourcePlaylistId: Int64 = 0) {
        var seen = Set<Int64>()
        let unique = songIds.filter { $0 > 0 && seen.insert($0).inserted }
        guard !unique.isEmpty else { return }
        playlistManager.open(PlaylistPanelRequest(mode: .add, songIds: unique, playlistId: sourcePlaylistId))
    }

    func requestDeletePlaylistConfirm(playlistId: Int64, name: String) {
        requestPlaylistConfirm(PlaylistConfirmPrompt(
            kind: .deleteSingle(playlistId, name),
            title: "删除歌单「\(name)」？",
            message: "删除后不可在客户端恢复。确认后系统会先读取完整快照并将名称、简介、可见性与全部曲目 ID 备份到本机，再提交删除并重新读取本人歌单列表确认缺席；不会改动你当前的播放队列。",
            confirmTitle: "备份并删除",
            isDestructive: true
        ))
    }

    func requestDeleteMultiplePlaylistsConfirm(ids: [Int64]) {
        let sorted = ids.sorted()
        guard !sorted.isEmpty else { return }
        requestPlaylistConfirm(PlaylistConfirmPrompt(
            kind: .deleteMultiple(sorted),
            title: "删除所选的 \(sorted.count) 个歌单？",
            message: "将逐个歌单执行完整的「备份 → 提交删除 → 读回本人歌单列表确认」，不并发、不使用批量移除接口，也不自动重试失败项。有未完成项会保留汇总提示。",
            confirmTitle: "逐个备份并删除",
            isDestructive: true
        ))
    }

    func requestRemoveSongsConfirm(playlistId: Int64, playlistName: String, songIds: [Int64]) {
        var seen = Set<Int64>()
        let unique = songIds.filter { $0 > 0 && seen.insert($0).inserted }
        guard !unique.isEmpty else { return }
        requestPlaylistConfirm(PlaylistConfirmPrompt(
            kind: .removeTracks(playlistId: playlistId, songIds: unique),
            title: "从「\(playlistName)」移除 \(unique.count) 首歌曲？",
            message: "云端移除成功以重新读取歌单完整 ID 列表为准；读取不完整时会标为待确认而不会误报成功。此操作只改云端歌单，不会改动当前播放队列。",
            confirmTitle: "确认移除",
            isDestructive: true
        ))
    }

    func requestSaveReorderConfirm(playlistId: Int64, playlistName: String, orderedIds: [Int64]) {
        requestPlaylistConfirm(PlaylistConfirmPrompt(
            kind: .reorder(playlistId: playlistId, orderedIds: orderedIds, playlistName: playlistName),
            title: "保存「\(playlistName)」的新顺序？",
            message: "将把全部 \(orderedIds.count) 首歌曲按当前调整的顺序提交云端整表更新（op=update）。系统只接受与当前歌单完全同集的列表，提交前先备份云端顺序，提交后无论业务码为何都重新读取并比对完整顺序；读回不一致会判为未确认。不会改动当前播放队列。",
            confirmTitle: "备份并保存顺序",
            isDestructive: false
        ))
    }

    func togglePlaylistSubscription(playlistId: Int64, hintSubscribed: Bool?) {
        playlistManager.toggleSubscription(playlistId: playlistId, hintSubscribed: hintSubscribed)
    }
}
