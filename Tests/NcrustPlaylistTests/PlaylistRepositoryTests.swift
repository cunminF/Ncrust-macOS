import XCTest
import NcrustCore
@testable import NcrustPlaylist

final class PlaylistRepositoryTests: XCTestCase {
    private func backupReturningTemp() -> @Sendable (PlaylistSnapshot) async throws -> URL {
        { _ in URL(fileURLWithPath: "/tmp/fake-playlist-backup.json") }
    }

    func testCreateAppliesDescriptionAndSongsWithoutReplayingCreation() async throws {
        let server = FakePlaylistServer()
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let command = PlaylistCommand(action: .create, draft: PlaylistDraft(name: "新歌单", description: "简介", privacy: 10), songIds: [5, 6])
        let result = try await repo.execute(command: command)
        XCTAssertEqual(result.outcome, .confirmed)
        XCTAssertEqual(server.writes.map(\.action), [.create, .description, .add])
        XCTAssertEqual(result.confirmedIds, Set([5, 6]))
        XCTAssertTrue(result.confirmedFields.contains(.create))
        XCTAssertNotNil(result.playlistId)
    }

    func testEditingUpdatesOnlyChangedFieldsAndVerifiesPrivacy() async throws {
        let server = FakePlaylistServer()
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let cmd = PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "新名", description: "简介", privacy: 0))
        let r1 = try await repo.execute(command: cmd)
        XCTAssertEqual(r1.outcome, .confirmed)
        XCTAssertEqual(server.writes.map(\.action), [.name, .description, .privacy])
        XCTAssertEqual(r1.snapshot?.info.privacy, 0)

        let r2 = try await repo.execute(command: cmd)
        XCTAssertEqual(r2.outcome, .confirmed)
        XCTAssertEqual(server.writes.count, 3, "already matching fields must not be re-submitted")
    }

    func testDuplicateBatchDoesNotImplyEveryTargetIsPresent() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in .duplicate } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.execute(command: PlaylistCommand(action: .add, playlistId: 42, songIds: [1, 3]))
        XCTAssertEqual(r.outcome, .partial)
        XCTAssertEqual(r.confirmedIds, [1])
        XCTAssertEqual(r.unresolvedIds, [3])
        XCTAssertEqual(server.writeCount, 1)
    }

    func testLostReadbackRemainsPendingAndRetryOnlyReads() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in server.withLock { $0.failReads = true }; return .success() } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let cmd = PlaylistCommand(action: .add, playlistId: 42, songIds: [3])
        let r1 = try await repo.execute(command: cmd)
        XCTAssertEqual(r1.outcome, .pending)
        XCTAssertEqual(server.writeCount, 1)

        server.withLock { $0.failReads = false; $0.handler = nil }
        server.setTrackIds(42, [1, 2, 3])
        let r2 = try await repo.verify(command: cmd)
        XCTAssertEqual(r2.outcome, .confirmed)
        XCTAssertEqual(server.writeCount, 1, "verify must never replay the write")
    }

    func testIncompleteSnapshotAndUnknownOwnerNeverAuthorizeWrites() async throws {
        let incomplete = FakePlaylistServer()
        incomplete.setTrackIds(42, [1, 2], complete: false)
        let unknownCreator = FakePlaylistServer()
        unknownCreator.updateInfo(42) { $0.creatorUserId = 0 }
        let special = FakePlaylistServer()
        special.updateInfo(42) { $0.specialType = 5 }
        let subscribedFlag = FakePlaylistServer()
        subscribedFlag.updateInfo(42) { $0.subscribed = true }
        let otherCreator = FakePlaylistServer()
        otherCreator.updateInfo(42) { $0.creatorUserId = 77 }

        for server in [incomplete, unknownCreator, special, subscribedFlag, otherCreator] {
            let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
            let r = try await repo.execute(command: PlaylistCommand(action: .remove, playlistId: 42, songIds: [1]))
            XCTAssertEqual(r.outcome, .failed)
            XCTAssertEqual(server.writeCount, 0)
        }
    }

    func testUnknownCreateResultHasNoInventedIDAndCannotBeRecreatedByVerify() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in .networkError("connection lost") } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let cmd = PlaylistCommand(action: .create, draft: PlaylistDraft(name: "新名", privacy: 10))
        let r1 = try await repo.execute(command: cmd)
        XCTAssertEqual(r1.outcome, .pending)
        XCTAssertNil(r1.playlistId)
        let r2 = try await repo.verify(command: cmd)
        XCTAssertEqual(r2.outcome, .pending)
        XCTAssertEqual(server.writeCount, 1)
    }

    func testCreateSuccessWithoutIDStaysPendingIncomplete() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in .success(createdPlaylistId: nil) } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.execute(command: PlaylistCommand(action: .create, draft: PlaylistDraft(name: "x", privacy: 10)))
        XCTAssertEqual(r.outcome, .pending)
        XCTAssertEqual(r.problem, .incomplete)
        XCTAssertNil(r.playlistId)
    }

    func testDeleteIsBlockedUntilBackupSucceedsAndConfirmsByCompleteListAbsence() async throws {
        let server = FakePlaylistServer()
        let defaultRepo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let blocked = try await defaultRepo.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(blocked.outcome, .failed)
        XCTAssertEqual(server.writeCount, 0)

        let failingBackup = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: { _ in
            throw PlaylistRequestError(problem: .network)
        })
        let rFail = try await failingBackup.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(rFail.outcome, .failed)
        XCTAssertEqual(server.writeCount, 0, "delete must never be submitted if backup fails")

        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let r = try await repo.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(r.outcome, .confirmed)
        XCTAssertEqual(server.writes.map(\.action), [.delete])
    }

    func testDeleteNeedsCompleteCollectionAbsenceNotDetail404OrIncompleteList() async throws {
        // 详情快照读不到（模拟删除后 404）但列表仍包含目标 -> 待确认而非成功
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in
            return PlaylistWriteResult.success()
        } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let stillThere = try await repo.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(stillThere.outcome, .pending)

        let server2 = FakePlaylistServer()
        server2.withLock { st in
            st.handler = { _ in
                server2.withLock { $0.failReads = true }
                return PlaylistWriteResult.success()
            }
        }
        let repo2 = PlaylistRepository(gateway: FakePlaylistGateway(server: server2), backupSnapshot: backupReturningTemp())
        // collection 读取 failReads 抛 network -> verify 内部捕获 -> PENDING
        let r2 = try await repo2.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(r2.outcome, .pending)

        let server3 = FakePlaylistServer()
        server3.withLock { st in
            st.collectionComplete = false
            st.collectionOverrideItems = []
            st.handler = { _ in PlaylistWriteResult.success() }
        }
        let repo3 = PlaylistRepository(gateway: FakePlaylistGateway(server: server3), backupSnapshot: backupReturningTemp())
        let r3 = try await repo3.execute(command: PlaylistCommand(action: .delete, playlistId: 42))
        XCTAssertEqual(r3.outcome, .pending, "incomplete collection missing target cannot prove deletion")
        XCTAssertEqual(r3.problem, .incomplete)
    }

    func testReorderRejectsPartialOrExtraIdSetsWithoutWritingOrBackup() async throws {
        let server = FakePlaylistServer()
        let backupCalled = LockedBox(false)
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: { _ in
            backupCalled.set(true)
            return URL(fileURLWithPath: "/tmp/x.json")
        })
        for order in [[Int64]([1]), [1, 2, 3], [1, 1], [], [1, -2]] {
            let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: order))
            XCTAssertEqual(r.outcome, .failed)
            XCTAssertEqual(r.problem, .invalid)
        }
        XCTAssertEqual(server.writeCount, 0)
        XCTAssertFalse(backupCalled.get())
    }

    func testReorderRefusedOnIncompleteSnapshot() async throws {
        let server = FakePlaylistServer()
        server.setTrackIds(42, [1, 2], complete: false)
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(r.problem, .incomplete)
        XCTAssertEqual(server.writeCount, 0)
    }

    func testReorderBacksUpBeforeWriteAndConfirmsOnlyExactReadbackOrder() async throws {
        let server = FakePlaylistServer()
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: { _ in
            server.withLock { $0.events.append("backup") }
            return URL(fileURLWithPath: "/tmp/reorder-backup.json")
        })
        let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
        XCTAssertEqual(r.outcome, .confirmed)
        XCTAssertEqual(r.snapshot?.trackIds, [2, 1])
        XCTAssertEqual(r.backupFile?.path, "/tmp/reorder-backup.json")
        XCTAssertEqual(server.writes.map(\.action), [.reorder])
        let events = server.events
        guard let bIdx = events.firstIndex(of: "backup"), let wIdx = events.firstIndex(of: "write:REORDER") else {
            XCTFail("missing backup or write event in \(events)")
            return
        }
        XCTAssertLessThan(bIdx, wIdx, "backup must happen before reorder submission")
    }

    func testReorderSuccessResponseWithoutMatchingReadbackCannotConfirm() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in .success() } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(r.problem, .rejected)
    }

    func testReorderAccepts514Or518WhenReadbackMatches() async throws {
        for code in [514, 518] {
            let server = FakePlaylistServer()
            server.withLock { $0.handler = { cmd in
                server.setTrackIds(42, cmd.songIds)
                return PlaylistWriteResult.failure(code: code, message: "partial")
            } }
            let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
            let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
            XCTAssertEqual(r.outcome, .confirmed, "readback match is the only authority (code \(code))")
        }
    }

    func testAccountSwitchAfterWritePreventsRemainingMutations() async throws {
        let server = FakePlaylistServer()
        let current = LockedBox(true)
        server.withLock { $0.handler = { _ in
            current.set(false)
            return .success(createdPlaylistId: 88)
        } }
        let repo = PlaylistRepository(
            gateway: FakePlaylistGateway(server: server),
            accountCurrent: { current.get() }
        )
        let r = try await repo.execute(command: PlaylistCommand(action: .create, draft: PlaylistDraft(name: "新名", description: "简介", privacy: 10), songIds: [5]))
        XCTAssertEqual(r.problem, .accountChanged)
        XCTAssertEqual(r.outcome, .failed)
        XCTAssertEqual(server.writeCount, 1)
    }

    func testCreateNetworkFailureAfterSubmissionIsPendingAndTracksOnlyLastUnresolved() async throws {
        let server = FakePlaylistServer()
        let createCount = LockedBox(0)
        server.withLock { $0.handler = { _ in
            createCount.update { $0 += 1 }
            return .networkError("timeout after send")
        } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.execute(command: PlaylistCommand(action: .create, draft: PlaylistDraft(name: "x", privacy: 10)))
        XCTAssertEqual(r.outcome, .pending)
        XCTAssertEqual(createCount.get(), 1)
    }

    func testCreateVerificationIncludesSongsAsWellAsMetadata() async throws {
        let server = FakePlaylistServer()
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.verify(command: PlaylistCommand(action: .create, playlistId: 42, draft: PlaylistDraft(name: "原名", description: "", privacy: 10), songIds: [7]))
        XCTAssertNotEqual(r.outcome, .confirmed)
        XCTAssertEqual(r.unresolvedIds, [7])
        XCTAssertEqual(server.writeCount, 0)
    }

    func testLaterBatchFailurePreservesExactConfirmedAndUnresolvedIDs() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { cmd in
            let count = server.withLock { $0.writes.count }
            if count == 1 {
                let cur = server.withLock { $0.snapshots[42]?.trackIds ?? [] }
                server.setTrackIds(42, cur + cmd.songIds)
                return .success()
            }
            return .rateLimited
        } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let all = (Int64(1)...Int64(600)).map { $0 }
        let r = try await repo.execute(command: PlaylistCommand(action: .add, playlistId: 42, songIds: all))
        XCTAssertEqual(r.outcome, .partial)
        XCTAssertEqual(r.confirmedIds, Set((Int64(1)...Int64(502)).map { $0 }))
        XCTAssertEqual(r.unresolvedIds, Set((Int64(503)...Int64(600)).map { $0 }))
        XCTAssertEqual(server.writes.map(\.songIds.count), [500, 98])
        XCTAssertEqual(r.problem, .rateLimit)
    }

    func testPrivacySuccessResponseWithoutMatchingReadbackCannotConfirmSave() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { _ in .success() } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.execute(command: PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "原名", description: "", privacy: 0)))
        XCTAssertEqual(r.outcome, .partial)
        XCTAssertFalse(r.confirmedFields.contains(.privacy))
        XCTAssertEqual(server.writes.map(\.action), [.privacy])
    }

    func testMetadataRateLimitStopsRemainingFieldsAndRetainsReadback() async throws {
        let server = FakePlaylistServer()
        server.withLock { $0.handler = { cmd in
            if cmd.action == .name {
                server.updateInfo(42) { $0.name = cmd.draft!.trimmedName }
                return .success()
            }
            return .rateLimited
        } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.execute(command: PlaylistCommand(action: .name, playlistId: 42, draft: PlaylistDraft(name: "新名", description: "", privacy: 0)))
        XCTAssertEqual(r.outcome, .partial)
        XCTAssertEqual(r.problem, .rateLimit)
        XCTAssertEqual(r.snapshot?.info.name, "新名")
        XCTAssertEqual(r.snapshot?.info.privacy, 10)
        XCTAssertEqual(server.writeCount, 2)
    }

    func testIncompleteSnapshotCannotConfirmRemovedIDsEvenDuringReadOnlyRetry() async throws {
        let server = FakePlaylistServer()
        server.setTrackIds(42, [], complete: false)
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))
        let r = try await repo.verify(command: PlaylistCommand(action: .remove, playlistId: 42, songIds: [1]))
        XCTAssertEqual(r.outcome, .pending)
        XCTAssertTrue(r.confirmedIds.isEmpty)
        XCTAssertEqual(r.unresolvedIds, [1])
        XCTAssertEqual(server.writeCount, 0)
    }

    func testAddAndRemoveSubmitOnlyDeltaAndSkipNoOps() async throws {
        let server = FakePlaylistServer()
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server))

        let rNoop = try await repo.execute(command: PlaylistCommand(action: .add, playlistId: 42, songIds: [1, 2]))
        XCTAssertEqual(rNoop.outcome, .confirmed)
        XCTAssertEqual(server.writeCount, 0, "already present songs are not re-submitted by repository")

        let rAdd = try await repo.execute(command: PlaylistCommand(action: .add, playlistId: 42, songIds: [2, 3, 3, 4]))
        XCTAssertEqual(rAdd.outcome, .confirmed)
        XCTAssertEqual(server.writes.last?.songIds, [3, 4], "only missing IDs submitted, duplicates collapsed")

        let rRem = try await repo.execute(command: PlaylistCommand(action: .remove, playlistId: 42, songIds: [2, 999]))
        XCTAssertEqual(rRem.outcome, .confirmed)
        XCTAssertEqual(server.writes.last?.action, .remove)
        XCTAssertEqual(server.writes.last?.songIds, [2], "only IDs actually present are submitted for removal")
    }

    func testVerifyNeverIssuesAnyWriteAcrossAllActions() async throws {
        let server = FakePlaylistServer()
        server.withLock { st in
            let other = PlaylistSummary(id: 77, name: "other", trackCount: 0, creatorUserId: 5, specialType: 0, privacy: 0, subscribed: false)
            st.snapshots[77] = PlaylistSnapshot(info: other, description: "", trackIds: [], idsComplete: true)
            st.subscribed.insert(77)
            st.collectionExtra = [other]
        }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let draft = PlaylistDraft(name: "原名", description: "", privacy: 10)
        let commands = [
            PlaylistCommand(action: .create, playlistId: 42, draft: draft, songIds: [1, 2]),
            PlaylistCommand(action: .add, playlistId: 42, songIds: [1]),
            PlaylistCommand(action: .remove, playlistId: 42, songIds: [9]),
            PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]),
            PlaylistCommand(action: .name, playlistId: 42, draft: draft),
            PlaylistCommand(action: .description, playlistId: 42, draft: draft),
            PlaylistCommand(action: .privacy, playlistId: 42, draft: draft),
            PlaylistCommand(action: .delete, playlistId: 42),
            PlaylistCommand(action: .subscribe, playlistId: 77),
            PlaylistCommand(action: .unsubscribe, playlistId: 77)
        ]
        for cmd in commands {
            _ = try await repo.verify(command: cmd)
        }
        XCTAssertEqual(server.writeCount, 0)
    }

    func testReorderReadbackNetworkFailureReturnsFailedOrPendingPerPolicy() async throws {
        let server = FakePlaylistServer()
        let didWrite = LockedBox(false)
        server.withLock { $0.handler = { _ in
            didWrite.set(true)
            server.withLock { $0.failReads = true }
            return .success()
        } }
        let repo = PlaylistRepository(gateway: FakePlaylistGateway(server: server), backupSnapshot: backupReturningTemp())
        let r = try await repo.execute(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
        XCTAssertEqual(r.outcome, .failed, "aligns with Android reorderVerify outside verify() wrapper")
        XCTAssertEqual(r.problem, .network)
        // 只读重试 verify 走 verify 内部 catch，网络读取失败返回 PENDING，绝不重放
        let rv = try await repo.verify(command: PlaylistCommand(action: .reorder, playlistId: 42, songIds: [2, 1]))
        XCTAssertEqual(rv.outcome, .pending)
        XCTAssertEqual(server.writeCount, 1)
    }
}
