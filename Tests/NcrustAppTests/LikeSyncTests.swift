import XCTest
import Foundation
import NcrustCore
import NcrustNetwork
@testable import NcrustApp

private final class SyncBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { self.value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); defer { lock.unlock() }; value = v }
    func update(_ body: (inout T) -> Void) { lock.lock(); defer { lock.unlock() }; body(&value) }
}

@MainActor
final class LikeSyncTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("like-sync-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func makeLoggedInApp(uid: Int64 = 9, initialLiked: [Int64] = []) async -> AppModel {
        let client = NcmAPIClient(storageDirectory: tempRoot.appendingPathComponent("store-\(UUID().uuidString)"))
        await client.updateCookieForExplicitLogin("MUSIC_U=likeTestToken; __csrf=csrf")
        let persistence = AppPersistence(directory: tempRoot.appendingPathComponent("persist-\(UUID().uuidString)"))
        persistence.saveLikedIds(Set(initialLiked))
        let app = AppModel(client: client, persistence: persistence)
        app.sessionState = .valid(userId: uid, nickname: "测试", avatarUrl: "", vip: .unknown)
        app.likeReadBackDelayForTesting = 1_000_000
        return app
    }

    private func song(_ id: Int64) -> Song {
        Song(id: id, name: "歌曲\(id)", artists: [ArtistItem(id: 1, name: "歌手")], durationMs: 120_000)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ cond: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return cond()
    }

    private func settleWorker(_ app: AppModel) async {
        // 先让 Task 起步（worker 在第一个 await 前同步置 likeSyncBusy=true）
        try? await Task.sleep(nanoseconds: 30_000_000)
        let idle = await waitUntil { !app.likeSyncBusy }
        XCTAssertTrue(idle, "like sync worker should finish in time")
    }

    private func okConfirmed(like: Bool) -> LikeWriteOutcome {
        LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "读回已确认")
    }

    func testLikeWriteOutcomeConfirmedOnlyByReadBack() {
        XCTAssertFalse(LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: nil, detail: "").isConfirmedSuccess)
        XCTAssertFalse(LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: false, detail: "").isConfirmedSuccess)
        XCTAssertFalse(LikeWriteOutcome(submitted: true, writeAccepted: false, code: 524, confirmedByReadBack: false, detail: "").isConfirmedSuccess)
        XCTAssertTrue(LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "").isConfirmedSuccess)
        XCTAssertTrue(LikeWriteOutcome(submitted: true, writeAccepted: false, code: 524, confirmedByReadBack: true, detail: "").isConfirmedSuccess, "若读回已处于期望状态，即便业务码非200也可据读回确认")
    }

    func testLikeWriteAcceptedCodesAre200And502Only() {
        XCTAssertTrue(NcmAPIClient.isLikeWriteAcceptedCode(200))
        XCTAssertTrue(NcmAPIClient.isLikeWriteAcceptedCode(502))
        for code in [301, 403, 405, 505, 514, 518, 524, -1] {
            XCTAssertFalse(NcmAPIClient.isLikeWriteAcceptedCode(code), "code \(code) must not be treated as accepted")
        }
    }

    func testToggleLikeOptimisticUIAndConfirmedClearsPending() async {
        let app = await makeLoggedInApp(initialLiked: [1])
        app.likeWriterForTesting = { _, _, _ in self.okConfirmed(like: true) }
        // 避免闭包强持 self 无影响（测试生命周期内释放）；调用 toggle 触发真实入口
        app.toggleLike(song: song(101))
        XCTAssertTrue(app.isLiked(101), "点击后乐观更新立即点亮红心")
        XCTAssertEqual(app.pendingLikes[101], true)
        await settleWorker(app)

        XCTAssertTrue(app.isLiked(101))
        XCTAssertTrue(app.pendingLikes.isEmpty, "读回确认后 pending 清除")
        let persisted = app.persistence.loadPendingLikes()
        XCTAssertTrue(persisted.items.isEmpty)
        XCTAssertEqual(persisted.ownerUid, 9)
        let attrs = try? FileManager.default.attributesOfItem(atPath: app.persistence.url(for: "pending_likes.json").path)
        XCTAssertEqual((attrs?[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testAcceptedWriteWithoutMatchingReadbackKeepsPendingAndNeverAutoReplaysInSameRun() async {
        let writeCount = SyncBox(0)
        let app = await makeLoggedInApp()
        app.likeWriterForTesting = { _, _, _ in
            writeCount.update { $0 += 1 }
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: false, detail: "写入已受理，读回暂未确认")
        }
        app.likedIdsReaderForTesting = { _ in .success([]) }

        app.setLike(song: song(101), like: true)
        await settleWorker(app)

        XCTAssertEqual(writeCount.get(), 1, "同一轮工作对同一未确认意图绝不自动重放写请求")
        XCTAssertEqual(app.pendingLikes, [101: true], "未获读回确认绝不能清 pending")
        XCTAssertTrue(app.isLiked(101), "期望方向在本地保留展示")
        XCTAssertNotNil(app.lastLikeSyncIssue)

        // 手动重试：方向只取 pending 表中的 true，成功后清 pending
        app.likeWriterForTesting = { _, desired, _ in self.okConfirmed(like: desired) }
        app.retryPendingLikes()
        await settleWorker(app)
        XCTAssertTrue(app.pendingLikes.isEmpty)
        XCTAssertTrue(app.isLiked(101))
    }

    func testLaggyReadbackConfirmedByDelayedReadOnlyCheckWithoutSecondWrite() async {
        let writeCount = SyncBox(0)
        let readCount = SyncBox(0)
        let app = await makeLoggedInApp()
        app.likeWriterForTesting = { _, _, _ in
            writeCount.update { $0 += 1 }
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 502, confirmedByReadBack: false, detail: "读回暂未同步")
        }
        app.likedIdsReaderForTesting = { _ in
            readCount.update { $0 += 1 }
            return .success([101])
        }

        app.setLike(song: song(101), like: true)
        await settleWorker(app)

        XCTAssertTrue(app.pendingLikes.isEmpty, "延迟只读复核看到目标状态后应确认")
        XCTAssertTrue(app.isLiked(101))
        XCTAssertEqual(writeCount.get(), 1, "延迟复核只读不写，绝不二次发写")
        XCTAssertEqual(readCount.get(), 1)
    }

    func testInFlightOldResponseNeverClearsOrOverwritesNewerIntent() async {
        let calls = SyncBox<[Bool]>([])
        let app = await makeLoggedInApp()
        app.likeWriterForTesting = { _, desired, _ in
            calls.update { $0.append(desired) }
            if desired {
                // 模拟 like=true 写入较慢，返回时本地已改主意要取消
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "ok")
        }

        app.setLike(song: song(101), like: true)
        // 第一次写进行中用户立刻改点取消红心
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(app.likeSyncBusy)
        app.setLike(song: song(101), like: false)
        XCTAssertFalse(app.isLiked(101), "取消意图立即反映到 UI")

        // 等所有在途与后续 desired=false 同步完成
        _ = await waitUntil { !app.likeSyncBusy && app.pendingLikes.isEmpty && calls.get().contains(false) }
        let finalIdle = await waitUntil { !app.likeSyncBusy }
        XCTAssertTrue(finalIdle)
        await settleWorker(app)

        XCTAssertFalse(app.isLiked(101), "旧的 like=true 响应绝不能把已取消的歌重新点亮")
        XCTAssertTrue(app.pendingLikes.isEmpty)
        XCTAssertEqual(calls.get(), [true, false], "旧意图与最新意图按序写入，中间无多余重放")
    }

    func testTripleToggleOnlyLatestDirectionSurvives() async {
        let desiredSeen = SyncBox<[Bool]>([])
        let app = await makeLoggedInApp()
        app.likeWriterForTesting = { _, desired, _ in
            desiredSeen.update { $0.append(desired) }
            try? await Task.sleep(nanoseconds: 100_000_000)
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "ok")
        }

        app.setLike(song: song(102), like: true)
        try? await Task.sleep(nanoseconds: 25_000_000)
        app.setLike(song: song(102), like: false)
        app.setLike(song: song(102), like: true) // 最终想要红心

        _ = await waitUntil(timeout: 6) { !app.likeSyncBusy && app.pendingLikes.isEmpty }
        await settleWorker(app)
        XCTAssertTrue(app.isLiked(102))
        XCTAssertTrue(app.pendingLikes.isEmpty)
        XCTAssertEqual(desiredSeen.get().last, true)
        XCTAssertEqual(desiredSeen.get(), [true], "同一次排队期间最终意图与首次一致时只发一次写（若不同也只按序发不重复）")
    }

    func testDifferentSongsDrainedInOnePassEvenWhenOneGets524() async {
        let writtenIds = SyncBox<[Int64]>([])
        let app = await makeLoggedInApp()
        app.likeWriterForTesting = { id, _, _ in
            writtenIds.update { $0.append(id) }
            if id == 102 {
                return LikeWriteOutcome(submitted: true, writeAccepted: false, code: 524, confirmedByReadBack: false, detail: "服务端返回 524 风控")
            }
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "ok")
        }

        app.setLike(song: song(101), like: true)
        app.setLike(song: song(102), like: true)
        app.setLike(song: song(103), like: true)
        _ = await waitUntil { !app.likeSyncBusy && app.pendingLikes.count == 1 }
        await settleWorker(app)

        XCTAssertEqual(app.pendingLikes, [102: true], "只有 524 失败项保留待同步，其他两首已确认清除")
        XCTAssertEqual(app.isLiked(101), true)
        XCTAssertTrue(app.isLiked(102))
        XCTAssertTrue(app.isLiked(103))
        XCTAssertEqual(writtenIds.get().sorted(), [101, 102, 103])
    }

    func testForeignAccountPendingNeverWrittenToNewAccountAndLegacyBoundToCurrent() async {
        let foreignApp = await makeLoggedInApp(uid: 10)
        foreignApp.pendingLikes = [55: true]
        foreignApp.pendingLikeOwnerUid = 9 // 旧账号 UID
        let foreignWrites = SyncBox(0)
        foreignApp.likeWriterForTesting = { _, _, _ in
            foreignWrites.update { $0 += 1 }
            return self.okConfirmed(like: true)
        }
        await foreignApp.processPendingLikes()
        XCTAssertEqual(foreignWrites.get(), 0, "旧账号遗留的 pending 绝不能写入新账号红心歌单")
        XCTAssertTrue(foreignApp.pendingLikes.isEmpty)

        let legacyApp = await makeLoggedInApp(uid: 20)
        legacyApp.pendingLikes = [66: true]
        legacyApp.pendingLikeOwnerUid = nil // 旧格式无 ownerUid
        let seenUids = SyncBox<[Int64?]>([])
        legacyApp.likeWriterForTesting = { _, _, uid in
            seenUids.update { $0.append(uid) }
            return self.okConfirmed(like: true)
        }
        await legacyApp.processPendingLikes()
        XCTAssertEqual(seenUids.get(), [20], "旧格式 pending 首次同步绑定当前会话 UID")
        XCTAssertTrue(legacyApp.pendingLikes.isEmpty)
    }

    func testToggleLikeWithoutLoginOpensLoginSheetAndWritesNothing() async {
        let client = NcmAPIClient(storageDirectory: tempRoot.appendingPathComponent("anon-store"))
        let app = AppModel(client: client, persistence: AppPersistence(directory: tempRoot.appendingPathComponent("anon-p")))
        app.sessionState = .loggedOut
        let writes = SyncBox(0)
        app.likeWriterForTesting = { _, _, _ in
            writes.update { $0 += 1 }
            return self.okConfirmed(like: true)
        }
        app.toggleLike(song: song(77))
        await settleWorker(app)
        XCTAssertTrue(app.loginSheetPresented)
        XCTAssertFalse(app.isLiked(77))
        XCTAssertTrue(app.pendingLikes.isEmpty)
        XCTAssertEqual(writes.get(), 0)
    }

    func testPendingEnvelopeRoundTripAndLegacyDictDecode() throws {
        let dir = tempRoot.appendingPathComponent("p-env")
        let store = AppPersistence(directory: dir)
        store.savePendingLikes([10: true, 20: false], ownerUid: 42)
        let loaded = store.loadPendingLikes()
        XCTAssertEqual(loaded.ownerUid, 42)
        XCTAssertEqual(loaded.items, [10: true, 20: false])

        let legacyData = try JSONEncoder().encode(["7": true] as [String: Bool])
        // Swift [Int64: Bool] JSONEncoder 编码为字符串键字典，兼容解码一致
        let legacyTyped = try JSONEncoder().encode([Int64(77): true] as [Int64: Bool])
        _ = legacyData
        try legacyTyped.write(to: store.url(for: "pending_likes.json"))
        let legacy = store.loadPendingLikes()
        XCTAssertNil(legacy.ownerUid)
        XCTAssertEqual(legacy.items, [77: true])
    }

    func testLikeAndUnlikeNeverTouchPlaybackQueue() async {
        let app = await makeLoggedInApp(initialLiked: [])
        app.likeWriterForTesting = { _, _, _ in self.okConfirmed(like: true) }
        let a = song(201), b = song(202), c = song(203)
        app.player.replaceQueue(uniqueSongs: [a, b, c], startIndex: 1, nextMode: .single, nextFmMode: false, sourceId: "q1", sourceTitle: "播放队列")
        app.likeWriterForTesting = { _, desired, _ in self.okConfirmed(like: desired) }

        app.toggleLike(song: a)
        _ = await waitUntil { app.pendingLikes.isEmpty && !app.likeSyncBusy }
        app.toggleLike(song: b) // b 已在 liked 中则取消
        app.setLike(song: b, like: false)
        _ = await waitUntil { app.pendingLikes.isEmpty && !app.likeSyncBusy }

        XCTAssertEqual(app.player.queue.map(\.id), [201, 202, 203])
        XCTAssertEqual(app.player.currentSong?.id, 202)
        XCTAssertEqual(app.player.mode, .single)
    }

    func testCanonicalLikedPlaylistPrefersSpecialTypeFiveAndCannotUseOrdinaryRemove() {
        let app = AppModel(
            client: NcmAPIClient(storageDirectory: tempRoot.appendingPathComponent("s")),
            persistence: AppPersistence(directory: tempRoot.appendingPathComponent("p"))
        )
        let lookalike = PlaylistSummary(id: 501, name: "我喜欢的音乐精选集", creatorUserId: 9, specialType: 0)
        let redHeart = PlaylistSummary(id: 502, name: "某测试用户喜欢的音乐", creatorUserId: 9, specialType: 5)
        app.userPlaylists = [lookalike, redHeart]
        XCTAssertEqual(app.canonicalLikedPlaylistId, 502, "specialType=5 优先于名字相似的普通歌单")
        XCTAssertTrue(app.isLikedPlaylist(detailId: 502, specialType: 5))
        XCTAssertFalse(app.isLikedPlaylist(detailId: 501, specialType: 0))
        XCTAssertFalse(redHeart.isOwnedBy(userId: 9), "红心歌单 specialType!=0 永不走普通歌单删曲通道")
    }

    func testAccountSwitchDuringWriteStopsPublishingResult() async {
        let app = await makeLoggedInApp(uid: 9)
        let calls = SyncBox(0)
        app.likeWriterForTesting = { _, _, _ in
            calls.update { $0 += 1 }
            try? await Task.sleep(nanoseconds: 150_000_000)
            return LikeWriteOutcome(submitted: true, writeAccepted: true, code: 200, confirmedByReadBack: true, detail: "ok")
        }
        app.setLike(song: song(88), like: true)
        try? await Task.sleep(nanoseconds: 40_000_000)
        // 在途写尚未返回时切账号（loginEpoch 递增）
        await app.client.updateCookieForExplicitLogin("MUSIC_U=differentAccountToken")
        await settleWorker(app)
        XCTAssertEqual(calls.get(), 1)
        XCTAssertNotNil(app.pendingLikes[88], "旧账号未获当前会话确认的意图不能因旧响应被错误清除")
    }
}
