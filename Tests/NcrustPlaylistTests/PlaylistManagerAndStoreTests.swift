import XCTest
import Foundation
import NcrustCore
@testable import NcrustPlaylist

@MainActor
final class PlaylistManagerAndStoreTests: XCTestCase {
    private var dirs: [URL] = []

    override func tearDown() async throws {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        dirs.removeAll()
        try await super.tearDown()
    }

    private func tempDir() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pl-mgr-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        dirs.append(url)
        return url
    }

    @MainActor
    private func makeManager(
        server: FakePlaylistServer,
        dir: URL,
        enabled: Bool = true,
        epochBox: LockedBox<Int>? = nil
    ) -> PlaylistManagerModel {
        let eb = epochBox ?? LockedBox(1)
        let gateway = FakePlaylistGateway(server: server)
        return PlaylistManagerModel(
            baseDirectory: dir,
            credentialProvider: { "MUSIC_U=fakeSecretCookie; __csrf=c1" },
            epochProvider: { eb.get() },
            deviceIdProvider: { String(repeating: "b", count: 32) },
            enabledProvider: { enabled },
            gatewayFactory: { _ in gateway }
        )
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return cond()
    }

    private func assertEventually(timeout: TimeInterval = 5.0, file: StaticString = #filePath, line: UInt = #line, _ cond: () -> Bool) async {
        let ok = await waitUntil(timeout: timeout, cond)
        XCTAssertTrue(ok, "condition not met within \(timeout)s", file: file, line: line)
    }

    func testPendingPersistRoundTripPermissionsAndNeverStoresCookie() throws {
        let dir = tempDir()
        let store = PlaylistFileStore(baseDirectory: dir)
        let cmd = PlaylistCommand(action: .create, playlistId: 77, draft: PlaylistDraft(name: "测试", description: "简介", privacy: 10), songIds: [5, 6, 7])
        try store.persistPending(uid: 9, command: cmd)
        let url = store.pendingFileURL(uid: 9)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let rawText = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(rawText.contains("MUSIC_U"))
        XCTAssertFalse(rawText.contains("fakeSecretCookie"))
        XCTAssertEqual(store.restorePending(uid: 9), cmd)

        let nilDraft = PlaylistCommand(action: .delete, playlistId: 77)
        try store.persistPending(uid: 9, command: nilDraft)
        let restoredNil = store.restorePending(uid: 9)
        XCTAssertEqual(restoredNil?.draft, nil)
        XCTAssertEqual(restoredNil?.action, .delete)

        store.clearPending(uid: 9)
        XCTAssertNil(store.restorePending(uid: 9))
    }

    func testBackupWritesCompleteSnapshot0600AndRejectsIncomplete() throws {
        let dir = tempDir()
        let store = PlaylistFileStore(baseDirectory: dir)
        let info = PlaylistSummary(id: 42, name: "原名", trackCount: 3, creatorUserId: 9, specialType: 0, privacy: 10, subscribed: false, description: "描述")
        let snap = PlaylistSnapshot(info: info, description: "描述", trackIds: [30, 10, 20], idsComplete: true)
        let url = try store.backup(uid: 9, snapshot: snap)
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "playlist-backups")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        XCTAssertEqual(obj["version"] as? Int, 1)
        XCTAssertEqual(obj["owner"] as? Int, 9)
        XCTAssertEqual(obj["id"] as? Int, 42)
        XCTAssertEqual(obj["name"] as? String, "原名")
        XCTAssertEqual(obj["description"] as? String, "描述")
        XCTAssertEqual(obj["privacy"] as? Int, 10)
        XCTAssertEqual((obj["tracks"] as? [Int])?.map { Int($0) }, [30, 10, 20])

        let incomplete = PlaylistSnapshot(info: info, description: "", trackIds: [1], idsComplete: false)
        XCTAssertThrowsError(try store.backup(uid: 9, snapshot: incomplete))
    }

    func testDisabledSwitchBlocksAllEntrypoints() async {
        let server = FakePlaylistServer()
        let pm = makeManager(server: server, dir: tempDir(), enabled: false)
        pm.open(PlaylistPanelRequest(mode: .create))
        pm.perform(PlaylistPanelRequest(mode: .remove, songIds: [1], playlistId: 42))
        pm.deletePlaylists(ids: [42])
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(pm.panel.visible)
        XCTAssertFalse(pm.batch.visible)
        XCTAssertEqual(server.writeCount, 0)
    }

    func testConfirmedCreatePersistsPendingBeforeWriteThenClearsAndEmitsNotice() async throws {
        let server = FakePlaylistServer()
        let dir = tempDir()
        let store = PlaylistFileStore(baseDirectory: dir)
        let revisionCallbacks = LockedBox(0)
        let pendingSeenAtWrite = LockedBox(false)

        server.withLock { $0.handler = { cmd in
            if cmd.action == .create {
                if FileManager.default.fileExists(atPath: store.pendingFileURL(uid: 9).path) {
                    pendingSeenAtWrite.set(true)
                }
                return nil // 走默认模拟创建
            }
            return nil
        } }

        let pm = makeManager(server: server, dir: dir)
        pm.onRevision = { _ in revisionCallbacks.update { $0 += 1 } }

        pm.open(PlaylistPanelRequest(mode: .create))
        XCTAssertTrue(pm.panel.visible)
        await assertEventually { !pm.panel.loading }

        pm.updateDraft { d in
            var next = d
            next.name = "我的新歌单"
            next.description = "简介文字"
            next.privacy = 10
            return next
        }
        XCTAssertTrue(pm.panel.draft.valid)
        pm.submit()

        await assertEventually { pm.panel.result == nil && pm.notice != nil && !pm.panel.busy }
        XCTAssertEqual(pm.notice?.kind, .created)
        XCTAssertEqual(pm.notice?.playlistId, 100)
        XCTAssertFalse(pm.panel.visible, "confirmed result auto-dismisses panel")
        XCTAssertTrue(pendingSeenAtWrite.get(), "pending command must be persisted BEFORE any write request")
        XCTAssertNil(store.restorePending(uid: 9), "pending cleared after confirmed")
        XCTAssertGreaterThanOrEqual(revisionCallbacks.get(), 1)
    }

    func testPendingPersistenceFailureAbortsBeforeAnyNetworkWrite() async throws {
        let dir = tempDir()
        // 用普通文件占用 playlist_pending 目录名，让 pending 写入必然失败
        let blocker = dir.appendingPathComponent("playlist_pending")
        try Data("blocker".utf8).write(to: blocker)

        let server = FakePlaylistServer()
        let pm = makeManager(server: server, dir: dir)
        pm.perform(PlaylistPanelRequest(mode: .remove, songIds: [1], playlistId: 42))

        await assertEventually { pm.panel.visible && pm.panel.result != nil }
        XCTAssertEqual(pm.panel.result?.outcome, .failed)
        XCTAssertEqual(server.writeCount, 0, "must never submit cloud write if local pending journal cannot be persisted")
    }

    func testPendingRetryAfterRestartOnlyReadsAndNeverReplays() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.applyWrites = false }
        let dir = tempDir()
        let pm1 = makeManager(server: server, dir: dir)

        pm1.perform(PlaylistPanelRequest(mode: .add, songIds: [3], playlistId: 42))
        await assertEventually { pm1.panel.visible && pm1.panel.result != nil }
        XCTAssertEqual(pm1.panel.result?.outcome, .pending)
        XCTAssertEqual(server.writeCount, 1)
        XCTAssertNotNil(PlaylistFileStore(baseDirectory: dir).restorePending(uid: 9))

        // 模拟进程重启：新实例从磁盘恢复 pending，只读核对
        let pm2 = makeManager(server: server, dir: dir)
        pm2.open(PlaylistPanelRequest(mode: .add, songIds: [3], playlistId: 42))
        await assertEventually { !pm2.panel.loading }
        XCTAssertEqual(pm2.panel.result?.outcome, .pending)
        XCTAssertNotNil(pm2.pendingCommand)

        // 服务器后来实际已生效，重新读取即确认，全程零重放
        server.setTrackIds(42, [1, 2, 3])
        pm2.retryRead()
        await assertEventually { pm2.notice != nil }
        XCTAssertEqual(pm2.notice?.kind, .added)
        XCTAssertEqual(server.writeCount, 1, "restart recovery verify must not replay ADD")
        XCTAssertNil(PlaylistFileStore(baseDirectory: dir).restorePending(uid: 9))
        XCTAssertFalse(pm2.panel.visible)
    }

    func testCloseHidesPanelWithoutCancellingInFlightWrite() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.writeDelayMs = 180 }
        let pm = makeManager(server: server, dir: tempDir())

        pm.perform(PlaylistPanelRequest(mode: .remove, songIds: [1], playlistId: 42))
        await assertEventually { pm.panel.busy }
        pm.close()
        XCTAssertFalse(pm.panel.visible)
        XCTAssertTrue(pm.panel.busy, "closing UI must not cancel the background cloud write")

        await assertEventually { pm.notice != nil && !pm.panel.busy }
        XCTAssertEqual(pm.notice?.kind, .removed)
        XCTAssertEqual(server.writeCount, 1)
        let ids = server.withLock { $0.snapshots[42]?.trackIds ?? [] }
        XCTAssertEqual(ids, [2])
    }

    func testPendingResultReopeningKeepsExistingTaskAndFinishClearsOnlyLocalRecord() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.applyWrites = false }
        let dir = tempDir()
        let pm = makeManager(server: server, dir: dir)

        pm.perform(PlaylistPanelRequest(mode: .remove, songIds: [1], playlistId: 42))
        await assertEventually { pm.panel.visible && pm.panel.result != nil }
        XCTAssertEqual(pm.panel.result?.outcome, .pending)

        pm.close()
        XCTAssertFalse(pm.panel.visible)
        XCTAssertNotNil(pm.pendingCommand)

        // 处于 PENDING 结果时再 open/perform 不启动新写入，只把原核对面板调回前台
        pm.open(PlaylistPanelRequest(mode: .create))
        XCTAssertTrue(pm.panel.visible)
        XCTAssertEqual(server.writeCount, 1)

        pm.finish()
        XCTAssertFalse(pm.panel.visible)
        XCTAssertNil(pm.pendingCommand)
        XCTAssertNil(PlaylistFileStore(baseDirectory: dir).restorePending(uid: 9))
        XCTAssertEqual(server.writeCount, 1)
    }

    func testBatchDeleteRunsOneByOneWithBackupAndSummarizesOnlyFailures() async throws {
        let server = FakePlaylistServer(defaultOwnedPlaylist: false)
        let me: Int64 = 9
        for id in [Int64(42), 43, 44] {
            let info = PlaylistSummary(id: id, name: "歌单\(id)", trackCount: 2, creatorUserId: me, specialType: 0, privacy: 0, subscribed: false)
            server.withLock { $0.snapshots[id] = PlaylistSnapshot(info: info, description: "", trackIds: [10, 20], idsComplete: true) }
        }
        server.withLock { st in
            st.writeDelayMs = 40
            st.handler = { cmd in
                if cmd.action == .delete && cmd.playlistId == 43 {
                    return PlaylistWriteResult.failure(code: 401, message: "无权限操作歌单")
                }
                return nil
            }
        }
        let dir = tempDir()
        let pm = makeManager(server: server, dir: dir)
        pm.deletePlaylists(ids: [42, 43, 44])

        await assertEventually { !pm.batch.running }
        XCTAssertEqual(pm.batch.deleted, 2)
        XCTAssertEqual(pm.batch.failed, 1)
        XCTAssertEqual(pm.batch.done, 3)
        XCTAssertTrue(pm.batch.visible, "partial failure batch keeps summary visible")
        XCTAssertEqual(pm.batch.problem, .permission)
        XCTAssertTrue(pm.batch.statusText.contains("无权限"))

        XCTAssertTrue(server.writes.allSatisfy { $0.action == .delete }, "batch delete never uses playlist/remove")
        XCTAssertEqual(server.withLock { $0.maxActiveWrites }, 1, "batch deletes run strictly one by one")

        let backups = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("playlist-backups").path)) ?? []
        XCTAssertEqual(backups.count, 3, "each attempted playlist backed up before delete attempt")
        // 歌单 42、44 已从模拟服务端删除，43 仍在
        XCTAssertNil(server.withLock { $0.snapshots[42] })
        XCTAssertNotNil(server.withLock { $0.snapshots[43] })
        XCTAssertNil(server.withLock { $0.snapshots[44] })
    }

    func testBatchDeleteAllConfirmedEmitsSingleNotice() async throws {
        let server = FakePlaylistServer()
        let pm = makeManager(server: server, dir: tempDir())
        pm.deletePlaylists(ids: [42])
        await assertEventually { pm.notice != nil && !pm.batch.visible }
        XCTAssertEqual(pm.notice?.kind, .deleted)
        XCTAssertEqual(pm.batch.failed, 0)
    }

    func testSubscriptionTriStateSemantics() {
        let pm = makeManager(server: FakePlaylistServer(defaultOwnedPlaylist: false), dir: tempDir())
        XCTAssertNil(pm.subscriptionOf(id: 77))

        let other = PlaylistSummary(id: 77, name: "别人的歌单", trackCount: 5, creatorUserId: 5, specialType: 0, privacy: 0, subscribed: true)
        pm.publishLibrary(ownerId: 9, collection: PlaylistCollection(items: [other], complete: false))
        XCTAssertEqual(pm.subscriptionOf(id: 77), true)
        XCTAssertNil(pm.subscriptionOf(id: 999), "incomplete list missing target is unknown, not false")

        pm.publishLibrary(ownerId: 9, collection: PlaylistCollection(items: [], complete: true))
        XCTAssertEqual(pm.subscriptionOf(id: 77), false)
    }

    func testSubscriptionConfirmedUpdatesLibraryAndNotice() async throws {
        let server = FakePlaylistServer(defaultOwnedPlaylist: false)
        let other = PlaylistSummary(id: 77, name: "别人的歌单", trackCount: 5, creatorUserId: 5, specialType: 0, privacy: 0, subscribed: false)
        server.withLock { $0.snapshots[77] = PlaylistSnapshot(info: other, description: "", trackIds: [], idsComplete: true) }
        let pm = makeManager(server: server, dir: tempDir())
        pm.publishLibrary(ownerId: 9, collection: PlaylistCollection(items: [], complete: true))
        XCTAssertEqual(pm.subscriptionOf(id: 77), false)

        pm.toggleSubscription(playlistId: 77, hintSubscribed: false)
        await assertEventually { pm.notice?.kind == .subscribed }
        XCTAssertEqual(pm.subscriptionOf(id: 77), true)
        XCTAssertFalse(pm.panel.visible)

        pm.toggleSubscription(playlistId: 77, hintSubscribed: true)
        await assertEventually { pm.notice?.kind == .unsubscribed }
        XCTAssertEqual(pm.subscriptionOf(id: 77), false)
    }

    func testAccountEpochChangeDuringWriteDiscardsOldResultsAndStopsFurtherWrites() async throws {
        let server = FakePlaylistServer()
        server.withLock { st in
            st.writeDelayMs = 120
            st.handler = { cmd in
                if cmd.action == .name { return nil }
                return nil
            }
        }
        let epochBox = LockedBox(1)
        let pm = makeManager(server: server, dir: tempDir(), epochBox: epochBox)
        pm.library = PlaylistLibrary(ownerId: 9, collection: .empty) // internal(set) accessible via @testable
        pm.open(PlaylistPanelRequest(mode: .edit, playlistId: 42))
        await assertEventually { !pm.panel.loading }
        pm.updateDraft { d in
            var next = d
            next.name = "新名字A"
            next.description = "新简介B"
            return next
        }
        pm.submit()
        await assertEventually { pm.panel.busy && server.writeCount >= 1 }

        // 第一次写入进行中切换账号代数
        epochBox.set(2)
        pm.accountChanged()
        XCTAssertFalse(pm.panel.visible)
        XCTAssertNil(pm.pendingCommand)
        XCTAssertNil(pm.library)

        // 等待旧任务自然结束：结果不得覆盖新账号状态，也不发后续字段写入
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(pm.panel.result, nil)
        XCTAssertEqual(pm.notice, nil)
        let writeActions = server.writes.map(\.action)
        XCTAssertFalse(writeActions.contains(.description), "account changed guard stops remaining field writes")
    }

    func testPerformOwnershipMismatchFailsPreCheckWithoutWrites() async throws {
        let server = FakePlaylistServer()
        let otherInfo = PlaylistSummary(id: 77, name: "别人", trackCount: 1, creatorUserId: 5, specialType: 0, privacy: 0, subscribed: false)
        server.withLock { $0.snapshots[77] = PlaylistSnapshot(info: otherInfo, description: "", trackIds: [1], idsComplete: true) }
        let pm = makeManager(server: server, dir: tempDir())

        pm.perform(PlaylistPanelRequest(mode: .remove, songIds: [1], playlistId: 77))
        await assertEventually { pm.panel.visible && pm.panel.problem != nil }
        XCTAssertEqual(pm.panel.problem, .permission)
        XCTAssertTrue(server.writes.isEmpty)
    }
}
