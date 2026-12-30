import XCTest
import NcrustCore
@testable import NcrustPlaylist

private final class SubGateway: PlaylistGateway, @unchecked Sendable {
    let me: Int64 = 9
    var target = PlaylistSummary(id: 77, name: "别人的歌单", trackCount: 30, creatorUserId: 5, specialType: 0, privacy: 0, subscribed: false)
    var subscribed = Set<Int64>()
    var complete = true
    var applyWrites = true
    var response = PlaylistWriteResult.success()
    var writes: [PlaylistCommand] = []

    func userId() async throws -> Int64 { me }

    func snapshot(id: Int64) async throws -> PlaylistSnapshot {
        PlaylistSnapshot(info: target, description: "", trackIds: [], idsComplete: true)
    }

    func collection(userId: Int64) async throws -> PlaylistCollection {
        let own = PlaylistSummary(id: 1, name: "我的", trackCount: 1, creatorUserId: me, specialType: 0, privacy: 0, subscribed: false)
        let sub = subscribed.sorted().map { sid -> PlaylistSummary in
            var info = target
            info.id = sid
            info.subscribed = true
            return info
        }
        return PlaylistCollection(items: [own] + sub, complete: complete)
    }

    func write(command: PlaylistCommand) async -> PlaylistWriteResult {
        writes.append(command)
        if applyWrites {
            switch command.action {
            case .subscribe: subscribed.insert(command.playlistId)
            case .unsubscribe: subscribed.remove(command.playlistId)
            default: break
            }
        }
        return response
    }
}

final class PlaylistSubscriptionTests: XCTestCase {
    func testSubscribeConfirmedOnlyByCollectionReadback() async throws {
        let g = SubGateway()
        let repo = PlaylistRepository(gateway: g)
        let r = try await repo.execute(command: PlaylistCommand(action: .subscribe, playlistId: 77))
        XCTAssertEqual(r.outcome, .confirmed)
        XCTAssertEqual(g.writes.map(\.action), [.subscribe])
    }

    func testAlreadyInRequestedStateSubmitsNothing() async throws {
        let g = SubGateway()
        g.subscribed.insert(77)
        let repo = PlaylistRepository(gateway: g)
        let rs = try await repo.execute(command: PlaylistCommand(action: .subscribe, playlistId: 77)); XCTAssertEqual(rs.outcome, .confirmed)
        g.subscribed.remove(77)
        let ru = try await repo.execute(command: PlaylistCommand(action: .unsubscribe, playlistId: 77)); XCTAssertEqual(ru.outcome, .confirmed)
        XCTAssertTrue(g.writes.isEmpty)
    }

    func testOwnOrUnknownAuthorPlaylistsNeverSubmitted() async throws {
        for creator in [Int64(9), Int64(0)] {
            let g = SubGateway()
            g.target.creatorUserId = creator
            let r = try await PlaylistRepository(gateway: g).execute(command: PlaylistCommand(action: .subscribe, playlistId: 77))
            XCTAssertEqual(r.outcome, .failed)
            XCTAssertEqual(r.problem, .permission)
            XCTAssertTrue(g.writes.isEmpty)
        }
    }

    func testIncompleteCollectionBeforeWritingRefusesToGuessState() async throws {
        let g = SubGateway()
        g.complete = false
        let r = try await PlaylistRepository(gateway: g).execute(command: PlaylistCommand(action: .unsubscribe, playlistId: 77))
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(r.problem, .incomplete)
        XCTAssertTrue(g.writes.isEmpty)
    }

    func testAcceptedWriteWithoutReadbackStaysPendingAndRetryOnlyReads() async throws {
        let g = SubGateway()
        g.applyWrites = false
        let repo = PlaylistRepository(gateway: g)
        let cmd = PlaylistCommand(action: .subscribe, playlistId: 77)
        let r1 = try await repo.execute(command: cmd)
        XCTAssertEqual(r1.outcome, .pending)
        g.subscribed.insert(77)
        let rv = try await repo.verify(command: cmd); XCTAssertEqual(rv.outcome, .confirmed)
        XCTAssertEqual(g.writes.count, 1)
    }

    func testUnsubscribeNeedsCompleteListWithoutTarget() async throws {
        let pendingG = SubGateway()
        pendingG.subscribed.insert(77)
        let repo = PlaylistRepository(gateway: SubProxyGateway(base: pendingG, completeAfterWrite: false))
        let rPending = try await repo.execute(command: PlaylistCommand(action: .unsubscribe, playlistId: 77))
        XCTAssertEqual(rPending.outcome, .pending, "看不见目标但列表不完整，不能当成已取消")

        let okG = SubGateway()
        okG.subscribed.insert(77)
        let rOK = try await PlaylistRepository(gateway: okG).execute(command: PlaylistCommand(action: .unsubscribe, playlistId: 77))
        XCTAssertEqual(rOK.outcome, .confirmed)
    }

    func testRejectedWriteWithoutEffectIsFailureNotSuccess() async throws {
        let g = SubGateway()
        g.applyWrites = false
        g.response = .failure(code: 400, message: "bad")
        let r = try await PlaylistRepository(gateway: g).execute(command: PlaylistCommand(action: .subscribe, playlistId: 77))
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(r.problem, .rejected)
    }

    func testSubscriptionPartialListEvidenceRules() async throws {
        let g = SubGateway()
        g.applyWrites = false
        g.complete = false
        let r = try await PlaylistRepository(gateway: g).execute(command: PlaylistCommand(action: .subscribe, playlistId: 77))
        XCTAssertEqual(r.outcome, .failed, "写前列表不完整仍拒绝提交")

        // verify 阶段目标出现在（哪怕不完整）列表里 -> 正面证据 CONFIRMED
        let g2 = SubGateway()
        g2.complete = false
        g2.subscribed.insert(77)
        let r2 = try await PlaylistRepository(gateway: g2).verify(command: PlaylistCommand(action: .subscribe, playlistId: 77))
        XCTAssertEqual(r2.outcome, .confirmed)
    }
}

private final class SubProxyGateway: PlaylistGateway, @unchecked Sendable {
    let base: SubGateway
    let completeAfterWrite: Bool
    init(base: SubGateway, completeAfterWrite: Bool) {
        self.base = base
        self.completeAfterWrite = completeAfterWrite
    }
    func userId() async throws -> Int64 { try await base.userId() }
    func snapshot(id: Int64) async throws -> PlaylistSnapshot { try await base.snapshot(id: id) }
    func collection(userId: Int64) async throws -> PlaylistCollection { try await base.collection(userId: userId) }
    func write(command: PlaylistCommand) async -> PlaylistWriteResult {
        let r = await base.write(command: command)
        if !completeAfterWrite { base.complete = false }
        return r
    }
}
