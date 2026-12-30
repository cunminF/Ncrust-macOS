import Foundation

/// 先读取权限，按固定动作提交，再读取目标状态。未知结果绝不触发第二次写入（verify 只读）。
public struct PlaylistRepository: Sendable {
    private let gateway: any PlaylistGateway
    private let accountCurrent: @Sendable () -> Bool
    private let backupSnapshot: @Sendable (PlaylistSnapshot) async throws -> URL

    public init(
        gateway: any PlaylistGateway,
        accountCurrent: @escaping @Sendable () -> Bool = { true },
        backupSnapshot: @escaping @Sendable (PlaylistSnapshot) async throws -> URL = { _ in
            throw PlaylistRequestError(problem: .invalid)
        }
    ) {
        self.gateway = gateway
        self.accountCurrent = accountCurrent
        self.backupSnapshot = backupSnapshot
    }

    private func checkAccount() throws {
        if !accountCurrent() { throw PlaylistRequestError(problem: .accountChanged) }
    }

    private func owned(id: Int64, uid: Int64) async throws -> PlaylistSnapshot {
        try checkAccount()
        let snapshot = try await gateway.snapshot(id: id)
        try checkAccount()
        if !snapshot.info.isOwnedBy(userId: uid) {
            throw PlaylistRequestError(problem: .permission)
        }
        return snapshot
    }

    public func execute(command: PlaylistCommand) async throws -> PlaylistResult {
        var target: Int64? = command.playlistId > 0 ? command.playlistId : nil
        var submitted = false
        do {
            try checkAccount()
            let uid = try await gateway.userId()
            if uid <= 0 { return failed(.login, target) }
            try checkAccount()

            if command.action == .create {
                guard command.draft?.valid == true else { return failed(.invalid, nil) }
                submitted = true
                let result = await submit(PlaylistCommand(action: .create, playlistId: 0, draft: command.draft, songIds: []))
                try checkAccount()
                guard result.kind == .success else {
                    return PlaylistResult(
                        outcome: result.kind == .networkError ? .pending : .failed,
                        problem: problemOf(result)
                    )
                }
                guard let newId = result.createdPlaylistId, newId > 0 else {
                    return PlaylistResult(outcome: .pending, problem: .incomplete)
                }
                target = newId
                let snapshot = try await owned(id: newId, uid: uid)
                let edited = try await edit(
                    command: PlaylistCommand(action: .create, playlistId: newId, draft: command.draft, songIds: []),
                    before: snapshot
                )
                if edited.outcome != .confirmed {
                    return PlaylistResult(
                        outcome: edited.outcome,
                        playlistId: newId,
                        snapshot: edited.snapshot,
                        confirmedIds: edited.confirmedIds,
                        unresolvedIds: Set(command.songIds),
                        problem: edited.problem,
                        confirmedFields: edited.confirmedFields.union([.create]),
                        backupFile: edited.backupFile
                    )
                }
                if !command.songIds.isEmpty {
                    let fresh = try await owned(id: newId, uid: uid)
                    let added = try await tracks(
                        command: PlaylistCommand(action: .add, playlistId: newId, draft: command.draft, songIds: command.songIds),
                        initial: fresh,
                        uid: uid
                    )
                    return PlaylistResult(
                        outcome: added.outcome == .failed ? .partial : added.outcome,
                        playlistId: newId,
                        snapshot: added.snapshot,
                        confirmedIds: added.confirmedIds,
                        unresolvedIds: added.unresolvedIds,
                        problem: added.problem,
                        confirmedFields: added.confirmedFields.union([.create]),
                        backupFile: added.backupFile
                    )
                }
                return PlaylistResult(
                    outcome: edited.outcome,
                    playlistId: newId,
                    snapshot: edited.snapshot,
                    confirmedIds: edited.confirmedIds,
                    unresolvedIds: edited.unresolvedIds,
                    problem: edited.problem,
                    confirmedFields: edited.confirmedFields.union([.create]),
                    backupFile: edited.backupFile
                )
            }

            guard let targetId = target else { return failed(.invalid, nil) }

            if command.action == .subscribe || command.action == .unsubscribe {
                let wanted = command.action == .subscribe
                let info = try await gateway.snapshot(id: targetId).info
                try checkAccount()
                if info.creatorUserId <= 0 || info.creatorUserId == uid {
                    return failed(.permission, targetId)
                }
                let before = try await gateway.collection(userId: uid)
                try checkAccount()
                if !before.complete { return failed(.incomplete, targetId) }
                if before.items.contains(where: { $0.id == targetId }) == wanted {
                    return PlaylistResult(outcome: .confirmed, playlistId: targetId)
                }
                submitted = true
                let written = await submit(command)
                return try await verifySubscription(id: targetId, uid: uid, wanted: wanted, failure: problemOf(written))
            }

            let snapshot = try await owned(id: targetId, uid: uid)
            try checkAccount()
            switch command.action {
            case .add, .remove:
                return try await tracks(command: command, initial: snapshot, uid: uid)
            case .reorder:
                return try await reorder(command: command, initial: snapshot, uid: uid)
            case .name, .description, .privacy:
                return try await edit(command: command, before: snapshot)
            case .delete:
                if !snapshot.idsComplete { return failed(.incomplete, targetId) }
                let backupURL = try await backupSnapshot(snapshot)
                try checkAccount()
                let written = await submit(command)
                var result = try await verify(command: command, id: targetId, failure: problemOf(written))
                result.backupFile = backupURL
                return result
            default:
                return failed(.invalid, targetId)
            }
        } catch {
            if error is CancellationError { throw error }
            let problem = (error as? PlaylistRequestError)?.problem ?? .network
            return PlaylistResult(
                outcome: (submitted && problem != .accountChanged) ? .pending : .failed,
                playlistId: target,
                problem: problem
            )
        }
    }

    private func edit(command: PlaylistCommand, before: PlaylistSnapshot) async throws -> PlaylistResult {
        guard let draft = command.draft, draft.valid else {
            return failed(.invalid, command.playlistId)
        }
        var changes: [PlaylistAction] = []
        if before.info.name != draft.trimmedName { changes.append(.name) }
        if before.description != draft.description { changes.append(.description) }
        if before.info.privacy != draft.privacy { changes.append(.privacy) }

        var failure: PlaylistProblem?
        for action in changes {
            try checkAccount()
            let next: PlaylistCommand
            switch action {
            case .name:
                next = PlaylistCommand(action: .name, playlistId: command.playlistId, draft: draft, songIds: [])
            case .description:
                next = PlaylistCommand(action: .description, playlistId: command.playlistId, draft: draft, songIds: [])
            default:
                next = PlaylistCommand(action: .privacy, playlistId: command.playlistId, draft: draft, songIds: [])
            }
            let result = await submit(next)
            if result.kind != .success {
                failure = problemOf(result)
                break
            }
        }
        return try await verify(command: command, id: command.playlistId, failure: failure)
    }

    private func tracks(command: PlaylistCommand, initial: PlaylistSnapshot, uid: Int64) async throws -> PlaylistResult {
        let targets = plUniquePreservingOrder(command.songIds)
        if targets.isEmpty || targets.contains(where: { $0 <= 0 }) {
            return failed(.invalid, command.playlistId)
        }
        if !initial.idsComplete {
            return failed(.incomplete, command.playlistId)
        }
        var snapshot = initial
        let add = command.action == .add
        let initialSet = Set(initial.trackIds)
        let remaining = targets.filter { initialSet.contains($0) != add }

        for batch in stride(from: 0, to: remaining.count, by: PlaylistProtocol.trackBatch).map({ Array(remaining[$0..<min($0 + PlaylistProtocol.trackBatch, remaining.count)]) }) {
            try checkAccount()
            let batchCommand = PlaylistCommand(action: command.action, playlistId: command.playlistId, draft: command.draft, songIds: batch)
            let result = await submit(batchCommand)
            try checkAccount()

            do {
                snapshot = try await owned(id: command.playlistId, uid: uid)
            } catch {
                if error is CancellationError { throw error }
                if (error as? PlaylistRequestError)?.problem == .accountChanged { throw error }
                return trackResult(command: command, snapshot: snapshot, problem: .network, forcePending: true)
            }
            if !snapshot.idsComplete {
                return trackResult(command: command, snapshot: snapshot, problem: .incomplete, forcePending: true)
            }

            let accepted = result.kind == .success || (add && result.kind == .duplicate)
            let snapSet = Set(snapshot.trackIds)
            let anyUnmatched = batch.contains { snapSet.contains($0) != add }
            if !accepted || anyUnmatched {
                return trackResult(command: command, snapshot: snapshot, problem: problemOf(result))
            }
        }
        return trackResult(command: command, snapshot: snapshot, problem: nil)
    }

    /// 整表替换仅接受与当前内容完全同集的全量顺序：写前备份，写后一律读回比对顺序，不看业务码定成败。
    private func reorder(command: PlaylistCommand, initial: PlaylistSnapshot, uid: Int64) async throws -> PlaylistResult {
        let order = command.songIds
        if order.isEmpty || order.contains(where: { $0 <= 0 }) || Set(order).count != order.count {
            return failed(.invalid, command.playlistId)
        }
        if !initial.idsComplete {
            return failed(.incomplete, command.playlistId)
        }
        if order.count != initial.trackIds.count || Set(order) != Set(initial.trackIds) {
            return failed(.invalid, command.playlistId)
        }
        let backupURL = try await backupSnapshot(initial)
        try checkAccount()
        let written = await submit(command)
        var result = try await reorderVerify(command: command, uid: uid, failure: problemOf(written))
        result.backupFile = backupURL
        return result
    }

    private func reorderVerify(command: PlaylistCommand, uid: Int64, failure: PlaylistProblem?) async throws -> PlaylistResult {
        let snapshot = try await owned(id: command.playlistId, uid: uid)
        let matches = snapshot.idsComplete && snapshot.trackIds == command.songIds
        return PlaylistResult(
            outcome: matches ? .confirmed : (!snapshot.idsComplete ? .pending : .failed),
            playlistId: command.playlistId,
            snapshot: snapshot,
            confirmedIds: matches ? Set(command.songIds) : [],
            unresolvedIds: matches ? [] : Set(command.songIds),
            problem: matches ? nil : (failure ?? .rejected)
        )
    }

    private func trackResult(
        command: PlaylistCommand,
        snapshot: PlaylistSnapshot,
        problem: PlaylistProblem?,
        forcePending: Bool = false
    ) -> PlaylistResult {
        let targets = Set(command.songIds)
        let snapSet = Set(snapshot.trackIds)
        let add = command.action == .add
        let confirmed: Set<Int64>
        if command.action == .remove && !snapshot.idsComplete {
            confirmed = []
        } else {
            confirmed = Set(command.songIds.filter { snapSet.contains($0) == add })
        }
        let unresolved = targets.subtracting(confirmed)
        return PlaylistResult(
            outcome: forcePending ? .pending : outcome(confirmed: confirmed.count, unresolved: unresolved.count, problem: problem),
            playlistId: command.playlistId,
            snapshot: snapshot,
            confirmedIds: confirmed,
            unresolvedIds: unresolved,
            problem: problem
        )
    }

    /// 只重新读取核对，绝不重放创建、删除或某个已提交批次。
    public func verify(command: PlaylistCommand, id: Int64? = nil, failure: PlaylistProblem? = nil) async throws -> PlaylistResult {
        let targetId = id ?? command.playlistId
        if targetId <= 0 {
            return PlaylistResult(outcome: .pending, problem: .incomplete)
        }
        do {
            try checkAccount()
            let uid = try await gateway.userId()
            if uid <= 0 { return failed(.login, targetId) }
            if command.action == .delete { return try await verifyDelete(id: targetId, uid: uid, failure: failure) }
            if command.action == .subscribe || command.action == .unsubscribe {
                return try await verifySubscription(id: targetId, uid: uid, wanted: command.action == .subscribe, failure: failure)
            }
            if command.action == .reorder {
                return try await reorderVerify(command: command, uid: uid, failure: failure)
            }
            let snapshot = try await owned(id: targetId, uid: uid)
            if command.action == .add || command.action == .remove {
                return trackResult(command: command, snapshot: snapshot, problem: failure, forcePending: !snapshot.idsComplete)
            }
            guard let draft = command.draft else { return failed(.invalid, targetId) }
            var fields = Set<PlaylistAction>()
            if snapshot.info.name == draft.trimmedName { fields.insert(.name) }
            if snapshot.description == draft.description { fields.insert(.description) }
            if snapshot.info.privacy == draft.privacy { fields.insert(.privacy) }

            let targets = Set(command.songIds)
            let snapSet = Set(snapshot.trackIds)
            let confirmed: Set<Int64> = command.action == .create ? targets.intersection(snapSet) : []
            let unresolved = targets.subtracting(confirmed)
            let out: PlaylistOutcome
            if !targets.isEmpty && !snapshot.idsComplete {
                out = .pending
            } else {
                out = outcome(confirmed: fields.count + confirmed.count, unresolved: 3 - fields.count + unresolved.count, problem: failure)
            }
            return PlaylistResult(
                outcome: out,
                playlistId: targetId,
                snapshot: snapshot,
                confirmedIds: confirmed,
                unresolvedIds: unresolved,
                problem: failure,
                confirmedFields: fields
            )
        } catch {
            if error is CancellationError { throw error }
            let problem = (error as? PlaylistRequestError)?.problem ?? .network
            return PlaylistResult(
                outcome: problem == .accountChanged ? .failed : .pending,
                playlistId: targetId,
                problem: problem
            )
        }
    }

    private func verifyDelete(id: Int64, uid: Int64, failure: PlaylistProblem?) async throws -> PlaylistResult {
        try checkAccount()
        let list = try await gateway.collection(userId: uid)
        try checkAccount()
        let absent = list.complete && list.items.allSatisfy { $0.id != id }
        return PlaylistResult(
            outcome: absent ? .confirmed : .pending,
            playlistId: id,
            problem: list.complete ? failure : .incomplete
        )
    }

    private func verifySubscription(id: Int64, uid: Int64, wanted: Bool, failure: PlaylistProblem?) async throws -> PlaylistResult {
        try checkAccount()
        let list = try await gateway.collection(userId: uid)
        try checkAccount()
        let present = list.items.contains { $0.id == id }
        if present && wanted {
            return PlaylistResult(outcome: .confirmed, playlistId: id)
        }
        if !present && !wanted && list.complete {
            return PlaylistResult(outcome: .confirmed, playlistId: id)
        }
        if !list.complete {
            return PlaylistResult(outcome: .pending, playlistId: id, problem: .incomplete)
        }
        if let failure, failure != .network {
            return failed(failure, id)
        }
        return PlaylistResult(outcome: .pending, playlistId: id, problem: failure)
    }

    private func submit(_ command: PlaylistCommand) async -> PlaylistWriteResult {
        do {
            try checkAccount()
        } catch {
            return .failure(code: 301, message: "account changed", httpCode: 200)
        }
        return await gateway.write(command: command)
    }

    private func problemOf(_ result: PlaylistWriteResult) -> PlaylistProblem? {
        switch result.kind {
        case .success: return nil
        case .rateLimited: return .rateLimit
        case .illegalRequest: return .permission
        case .networkError: return .network
        case .duplicate, .failure:
            switch result.businessCode {
            case 301: return .login
            case 401, 403: return .permission
            default: return .rejected
            }
        }
    }

    private func failed(_ problem: PlaylistProblem, _ id: Int64?) -> PlaylistResult {
        PlaylistResult(outcome: .failed, playlistId: id, problem: problem)
    }

    private func outcome(confirmed: Int, unresolved: Int, problem: PlaylistProblem?) -> PlaylistOutcome {
        if unresolved == 0 { return .confirmed }
        if confirmed > 0 { return .partial }
        if let problem, problem != .network { return .failed }
        return .pending
    }
}
