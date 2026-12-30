import Foundation
import NcrustCore
@testable import NcrustPlaylist

final class FakePlaylistServer: @unchecked Sendable {
    struct State {
        var me: Int64 = 9
        var snapshots: [Int64: PlaylistSnapshot] = [:]
        var collectionExtra: [PlaylistSummary] = []
        var collectionComplete: Bool = true
        var collectionOverrideItems: [PlaylistSummary]? = nil
        var applyWrites: Bool = true
        var failReads: Bool = false
        var writeDelayMs: Int = 0
        var activeWrites: Int = 0
        var maxActiveWrites: Int = 0
        var writes: [PlaylistCommand] = []
        var events: [String] = []
        var subscribed: Set<Int64> = []
        var nextCreatedId: Int64 = 100
        var lastCreatedID: Int64? = nil
        var handler: ((PlaylistCommand) -> PlaylistWriteResult?)? = nil
    }

    private let lock = NSLock()
    private var state = State()

    init(defaultOwnedPlaylist: Bool = true) {
        if defaultOwnedPlaylist {
            let info = PlaylistSummary(
                id: 42, name: "原名", coverUrl: "", trackCount: 2,
                creatorUserId: 9, specialType: 0, privacy: 10, subscribed: false, description: ""
            )
            state.snapshots[42] = PlaylistSnapshot(info: info, description: "", trackIds: [1, 2], idsComplete: true)
        }
    }

    func withLock<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    func setTrackIds(_ pid: Int64, _ ids: [Int64], complete: Bool = true) {
        withLock { st in
            guard var snap = st.snapshots[pid] else { return }
            snap.trackIds = ids
            var info = snap.info
            info.trackCount = ids.count
            snap.info = info
            snap.idsComplete = complete
            st.snapshots[pid] = snap
        }
    }

    func updateInfo(_ pid: Int64, _ mutate: (inout PlaylistSummary) -> Void) {
        withLock { st in
            guard var snap = st.snapshots[pid] else { return }
            var info = snap.info
            mutate(&info)
            snap.info = info
            st.snapshots[pid] = snap
        }
    }

    var writes: [PlaylistCommand] { withLock { $0.writes } }
    var writeCount: Int { withLock { $0.writes.count } }
    var events: [String] { withLock { $0.events } }
}

final class FakePlaylistGateway: PlaylistGateway, @unchecked Sendable {
    let server: FakePlaylistServer

    init(server: FakePlaylistServer) {
        self.server = server
    }

    func userId() async throws -> Int64 {
        try await Task.sleep(nanoseconds: 100_000)
        if server.withLock({ $0.failReads }) { throw PlaylistRequestError(problem: .network) }
        let me = server.withLock { $0.me }
        if me <= 0 { throw PlaylistRequestError(problem: .login) }
        return me
    }

    func snapshot(id: Int64) async throws -> PlaylistSnapshot {
        try await Task.sleep(nanoseconds: 100_000)
        let fail = server.withLock { st -> Bool in
            st.events.append("readSnapshot:\(id)")
            return st.failReads
        }
        if fail { throw PlaylistRequestError(problem: .network) }
        guard let snap = server.withLock({ $0.snapshots[id] }) else {
            throw PlaylistRequestError(problem: .network)
        }
        return snap
    }

    func collection(userId: Int64) async throws -> PlaylistCollection {
        try await Task.sleep(nanoseconds: 100_000)
        let fail = server.withLock { st -> Bool in
            st.events.append("readCollection")
            return st.failReads
        }
        if fail { throw PlaylistRequestError(problem: .network) }
        return server.withLock { st in
            let items: [PlaylistSummary]
            if let override = st.collectionOverrideItems {
                items = override
            } else {
                let all = st.snapshots.values.map(\.info).sorted { $0.id < $1.id } + st.collectionExtra
                var seen = Set<Int64>()
                items = all.compactMap { info in
                    guard info.id > 0, info.specialType == 0, seen.insert(info.id).inserted else { return nil }
                    if info.creatorUserId == st.me { return info }
                    return (info.subscribed || st.subscribed.contains(info.id)) ? info : nil
                }
            }
            return PlaylistCollection(items: items, complete: st.collectionComplete)
        }
    }

    func write(command: PlaylistCommand) async -> PlaylistWriteResult {
        let (delayMs, handler): (Int, ((PlaylistCommand) -> PlaylistWriteResult?)?) = server.withLock { st in
            st.writes.append(command)
            st.events.append("write:\(command.action.rawValue)")
            st.activeWrites += 1
            st.maxActiveWrites = max(st.maxActiveWrites, st.activeWrites)
            return (st.writeDelayMs, st.handler)
        }
        defer {
            server.withLock { st in st.activeWrites -= 1 }
        }
        if delayMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        }

        if let handler, let custom = handler(command) {
            return custom
        }

        let apply = server.withLock { $0.applyWrites }
        if apply {
            let createdID = applyWriteToState(command)
            return PlaylistWriteResult.success(createdPlaylistId: createdID)
        }
        return PlaylistWriteResult.success(createdPlaylistId: nil)
    }

    private func applyWriteToState(_ command: PlaylistCommand) -> Int64? {
        server.withLock { st in
            switch command.action {
            case .create:
                let draft = command.draft ?? PlaylistDraft.defaultNew
                let newId = st.nextCreatedId
                st.nextCreatedId += 1
                st.lastCreatedID = newId
                let info = PlaylistSummary(
                    id: newId, name: draft.trimmedName, trackCount: 0,
                    creatorUserId: st.me, specialType: 0, privacy: draft.privacy, subscribed: false,
                    description: ""
                )
                st.snapshots[newId] = PlaylistSnapshot(info: info, description: "", trackIds: [], idsComplete: true)
                return newId
            case .name:
                if let d = command.draft {
                    st.snapshots[command.playlistId]?.info.name = d.trimmedName
                }
            case .description:
                if let d = command.draft {
                    st.snapshots[command.playlistId]?.description = d.description
                    st.snapshots[command.playlistId]?.info.description = d.description
                }
            case .privacy:
                if let d = command.draft {
                    st.snapshots[command.playlistId]?.info.privacy = d.privacy
                }
            case .add:
                if var snap = st.snapshots[command.playlistId] {
                    let merged = snap.trackIds + command.songIds.filter { !snap.trackIds.contains($0) }
                    snap.trackIds = merged
                    snap.info.trackCount = merged.count
                    st.snapshots[command.playlistId] = snap
                }
            case .remove:
                if var snap = st.snapshots[command.playlistId] {
                    let ids = snap.trackIds.filter { !command.songIds.contains($0) }
                    snap.trackIds = ids
                    snap.info.trackCount = ids.count
                    st.snapshots[command.playlistId] = snap
                }
            case .reorder:
                if var snap = st.snapshots[command.playlistId] {
                    snap.trackIds = command.songIds
                    st.snapshots[command.playlistId] = snap
                }
            case .delete:
                st.snapshots.removeValue(forKey: command.playlistId)
                st.subscribed.remove(command.playlistId)
            case .subscribe:
                st.subscribed.insert(command.playlistId)
                st.snapshots[command.playlistId]?.info.subscribed = true
            case .unsubscribe:
                st.subscribed.remove(command.playlistId)
                st.snapshots[command.playlistId]?.info.subscribed = false
            }
            return nil
        }
    }
}
