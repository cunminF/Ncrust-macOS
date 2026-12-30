import Foundation
import Observation
import NcrustCore
import NcrustNetwork

public enum PlaylistPanelMode: String, Equatable, Sendable {
    case add = "ADD"
    case create = "CREATE"
    case edit = "EDIT"
    case remove = "REMOVE"
    case delete = "DELETE"
    case reorder = "REORDER"
    case subscribe = "SUBSCRIBE"
    case unsubscribe = "UNSUBSCRIBE"
}

public struct PlaylistPanelRequest: Equatable, Sendable {
    public var mode: PlaylistPanelMode
    public var songIds: [Int64]
    public var playlistId: Int64

    public init(mode: PlaylistPanelMode, songIds: [Int64] = [], playlistId: Int64 = 0) {
        self.mode = mode
        self.songIds = songIds
        self.playlistId = playlistId
    }
}

public struct PlaylistPanelState: Equatable, Sendable {
    public var visible: Bool = false
    public var request: PlaylistPanelRequest? = nil
    public var loading: Bool = false
    public var busy: Bool = false
    public var ownerId: Int64 = 0
    public var collection: PlaylistCollection = .empty
    public var snapshot: PlaylistSnapshot? = nil
    public var draft: PlaylistDraft = PlaylistDraft.defaultNew
    public var problem: PlaylistProblem? = nil
    public var result: PlaylistResult? = nil
    public var backupFile: URL? = nil
    public var background: Bool = false
    public var targetName: String = ""

    public init() {}

    public var working: Bool {
        background && (loading || busy)
    }
}

public enum PlaylistNoticeKind: String, Equatable, Sendable {
    case added
    case removed
    case reordered
    case created
    case saved
    case deleted
    case subscribed
    case unsubscribed
}

public struct PlaylistNotice: Equatable, Sendable {
    public var serial: Int64
    public var kind: PlaylistNoticeKind
    public var count: Int
    public var name: String
    public var playlistId: Int64?

    public var message: String {
        switch kind {
        case .added:
            return name.isEmpty ? "已添加 \(count) 首歌曲" : "已将歌曲添加到「\(name)」"
        case .removed:
            return "已从「\(name)」移除 \(count) 首歌曲"
        case .reordered:
            return "已保存「\(name)」的歌曲顺序（\(count) 首）"
        case .created:
            return "已创建歌单「\(name)」"
        case .saved:
            return "歌单「\(name)」信息已保存"
        case .deleted:
            return count > 1 ? "已删除 \(count) 个歌单" : "已删除歌单"
        case .subscribed:
            return name.isEmpty ? "已收藏歌单" : "已收藏「\(name)」"
        case .unsubscribed:
            return name.isEmpty ? "已取消收藏歌单" : "已取消收藏「\(name)」"
        }
    }

    public var actionTitle: String? {
        guard playlistId != nil else { return nil }
        switch kind {
        case .created: return "打开歌单"
        case .added, .saved, .reordered, .subscribed: return "查看歌单"
        default: return nil
        }
    }
}

public struct PlaylistLibrary: Equatable, Sendable {
    public var ownerId: Int64
    public var collection: PlaylistCollection

    public init(ownerId: Int64, collection: PlaylistCollection) {
        self.ownerId = ownerId
        self.collection = collection
    }
}

public struct PlaylistBatch: Equatable, Sendable {
    public var visible: Bool = false
    public var running: Bool = false
    public var total: Int = 0
    public var done: Int = 0
    public var deleted: Int = 0
    public var failed: Int = 0
    public var problem: PlaylistProblem? = nil

    public init(visible: Bool = false, running: Bool = false, total: Int = 0, done: Int = 0, deleted: Int = 0, failed: Int = 0, problem: PlaylistProblem? = nil) {
        self.visible = visible
        self.running = running
        self.total = total
        self.done = done
        self.deleted = deleted
        self.failed = failed
        self.problem = problem
    }

    public var statusText: String {
        if running {
            return "正在逐个删除歌单：\(done)/\(total)（已删除 \(deleted)，失败 \(failed)）"
        }
        if failed > 0 {
            let reason = problem.map { $0.displayText } ?? "未知原因"
            return "删除结束：已确认删除 \(deleted) 个，失败/未完成 \(failed) 个。首个失败原因：\(reason)"
        }
        return "已确认删除 \(deleted) 个歌单"
    }
}

/// 线程安全的任务代次盒：传给非隔离仓库的 accountCurrent 闭包，切号/新任务立即作废旧任务。
private final class GenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0

    func set(_ newValue: Int64) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }

    func current() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// 应用级歌单管理协调器（对齐安卓 PlaylistManager，账号隔离用 loginEpoch 而非整串 Cookie 比较）。
@MainActor
@Observable
public final class PlaylistManagerModel {
    public internal(set) var panel: PlaylistPanelState = PlaylistPanelState()
    public internal(set) var batch: PlaylistBatch = PlaylistBatch()
    public internal(set) var revision: Int64 = 0
    public internal(set) var notice: PlaylistNotice? = nil
    public internal(set) var library: PlaylistLibrary? = nil
    public private(set) var pendingCommand: PlaylistCommand? = nil

    public var activeTargetPlaylistId: Int64? {
        guard panel.busy || panel.working else { return nil }
        return pendingCommand?.playlistId ?? panel.request?.playlistId
    }

    public var onNotice: ((PlaylistNotice) -> Void)?
    public var onRevision: ((Int64?) -> Void)?
    public var onAuthProblem: ((PlaylistProblem) -> Void)?

    private let fileStore: PlaylistFileStore
    private let credentialProvider: () -> String?
    private let epochProvider: @Sendable () -> Int
    private let deviceIdProvider: () -> String
    @ObservationIgnored public var enabledProvider: () -> Bool
    private let gatewayFactory: (String) -> any PlaylistGateway
    private let generationBox = GenerationBox()

    private var generation: Int64 = 0
    private var batchGeneration: Int64 = 0
    private var currentCredential: String = ""
    private var lastObservedEpoch: Int
    private var noticeSerial: Int64 = 0

    public init(
        baseDirectory: URL,
        credentialProvider: @escaping () -> String?,
        epochProvider: @escaping @Sendable () -> Int,
        deviceIdProvider: @escaping () -> String,
        enabledProvider: @escaping () -> Bool,
        gatewayFactory: @escaping (String) -> any PlaylistGateway
    ) {
        self.fileStore = PlaylistFileStore(baseDirectory: baseDirectory)
        self.credentialProvider = credentialProvider
        self.epochProvider = epochProvider
        self.deviceIdProvider = deviceIdProvider
        self.enabledProvider = enabledProvider
        self.gatewayFactory = gatewayFactory
        self.lastObservedEpoch = epochProvider()
    }

    public convenience init(
        client: NcmAPIClient,
        baseDirectory: URL,
        enabledProvider: @escaping () -> Bool,
        writeGate: PlaylistWriteGate = .shared,
        onBusinessCode: (@Sendable (Int) -> Void)? = nil
    ) {
        self.init(
            baseDirectory: baseDirectory,
            credentialProvider: { client.cookieSession.cookie },
            epochProvider: { client.sessionEpoch() },
            deviceIdProvider: { client.cookieSession.deviceId },
            enabledProvider: enabledProvider,
            gatewayFactory: { credential in
                NetworkPlaylistGateway(
                    client: client,
                    credential: credential,
                    deviceId: client.cookieSession.deviceId,
                    writeGate: writeGate,
                    onBusinessCode: onBusinessCode
                )
            }
        )
    }

    public var enabled: Bool { enabledProvider() }

    public var isWorking: Bool {
        panel.busy || panel.loading || batch.running
    }

    private func current(_ token: Int64, _ epoch: Int) -> Bool {
        token == generation && epochProvider() == epoch
    }

    private func publish(_ token: Int64, _ epoch: Int, _ transform: (inout PlaylistPanelState) -> Void) {
        guard current(token, epoch) else { return }
        transform(&panel)
    }

    public func accountChanged() {
        let nowEpoch = epochProvider()
        guard nowEpoch != lastObservedEpoch else { return }
        lastObservedEpoch = nowEpoch
        generation &+= 1
        generationBox.set(generation)
        currentCredential = ""
        pendingCommand = nil
        panel = PlaylistPanelState()
        library = nil
        revision &+= 1
        onRevision?(nil)
    }

    private func requestFor(_ command: PlaylistCommand) -> PlaylistPanelRequest {
        let mode: PlaylistPanelMode
        switch command.action {
        case .create: mode = .create
        case .add: mode = .add
        case .remove: mode = .remove
        case .delete: mode = .delete
        case .reorder: mode = .reorder
        case .subscribe: mode = .subscribe
        case .unsubscribe: mode = .unsubscribe
        default: mode = .edit
        }
        return PlaylistPanelRequest(mode: mode, songIds: command.songIds, playlistId: command.playlistId)
    }

    // MARK: - 打开（表单 / 选择器）

    public func open(_ request: PlaylistPanelRequest) {
        guard enabledProvider() else { return }
        accountChanged()
        if panel.busy || panel.result.map({ $0.outcome == .pending || $0.outcome == .partial }) == true {
            panel.visible = true
            return
        }
        let credential = credentialProvider() ?? ""
        let epoch = epochProvider()
        currentCredential = credential
        generation &+= 1
        let token = generation
        generationBox.set(token)
        panel = PlaylistPanelState()
        panel.visible = true
        panel.request = request
        panel.loading = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !credential.isEmpty else {
                self.publish(token, epoch) { $0.loading = false; $0.problem = .login }
                return
            }
            do {
                let gateway = self.gatewayFactory(credential)
                let uid = try await gateway.userId()
                guard self.current(token, epoch) else { return }

                if let restored = self.fileStore.restorePending(uid: uid) {
                    self.pendingCommand = restored
                    self.publish(token, epoch) { state in
                        state.loading = false
                        state.request = self.requestFor(restored)
                        state.ownerId = uid
                        state.draft = restored.draft ?? PlaylistDraft.defaultNew
                        state.result = PlaylistResult(
                            outcome: .pending,
                            playlistId: restored.playlistId > 0 ? restored.playlistId : nil,
                            problem: .incomplete
                        )
                    }
                    return
                }

                let list = request.mode == .add
                    ? try await gateway.collection(userId: uid)
                    : PlaylistCollection.empty
                let snapshot = request.playlistId > 0
                    ? try await gateway.snapshot(id: request.playlistId)
                    : nil
                guard self.current(token, epoch) else { return }

                self.publish(token, epoch) { state in
                    state.loading = false
                    state.ownerId = uid
                    state.collection = list
                    state.snapshot = snapshot
                    if let snapshot {
                        state.draft = PlaylistDraft(name: snapshot.info.name, description: snapshot.description, privacy: snapshot.info.privacy)
                        if !snapshot.info.isOwnedBy(userId: uid) {
                            state.problem = .permission
                        }
                    } else {
                        state.draft = PlaylistDraft.defaultNew
                    }
                }
            } catch {
                if error is CancellationError { return }
                let problem = (error as? PlaylistRequestError)?.problem ?? .network
                self.publish(token, epoch) { $0.loading = false; $0.problem = problem }
                if problem == .login { self.onAuthProblem?(.login) }
            }
        }
    }

    // MARK: - 已在页内确认过的动作：后台执行，不弹表单，非确认结果才调出核对面板

    public func perform(_ request: PlaylistPanelRequest) {
        guard enabledProvider() else { return }
        accountChanged()
        if panel.busy || panel.loading || panel.result.map({ $0.outcome == .pending || $0.outcome == .partial }) == true {
            panel.visible = true
            panel.background = false
            return
        }
        let credential = credentialProvider() ?? ""
        let epoch = epochProvider()
        currentCredential = credential
        generation &+= 1
        let token = generation
        generationBox.set(token)

        panel = PlaylistPanelState()
        panel.request = request
        panel.loading = true
        panel.background = true

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if credential.isEmpty { throw PlaylistRequestError(problem: .login) }
                let gateway = self.gatewayFactory(credential)
                let uid = try await gateway.userId()
                guard self.current(token, epoch) else { return }

                if let restored = self.fileStore.restorePending(uid: uid) {
                    self.pendingCommand = restored
                    self.publish(token, epoch) { state in
                        state.loading = false
                        state.background = false
                        state.visible = true
                        state.request = self.requestFor(restored)
                        state.ownerId = uid
                        state.draft = restored.draft ?? PlaylistDraft.defaultNew
                        state.result = PlaylistResult(
                            outcome: .pending,
                            playlistId: restored.playlistId > 0 ? restored.playlistId : nil,
                            problem: .incomplete
                        )
                    }
                    return
                }

                let snapshot = request.playlistId > 0
                    ? try await gateway.snapshot(id: request.playlistId)
                    : nil
                guard self.current(token, epoch) else { return }

                let subscription = request.mode == .subscribe || request.mode == .unsubscribe
                if let snapshot, snapshot.info.isOwnedBy(userId: uid) == subscription {
                    throw PlaylistRequestError(problem: .permission)
                }

                self.publish(token, epoch) { state in
                    state.loading = false
                    state.ownerId = uid
                    state.snapshot = snapshot
                    state.targetName = snapshot?.info.name ?? ""
                }
                if self.current(token, epoch) {
                    self.submit(targetId: 0)
                }
            } catch {
                if error is CancellationError { return }
                let problem = (error as? PlaylistRequestError)?.problem ?? .network
                self.publish(token, epoch) {
                    $0.loading = false
                    $0.background = false
                    $0.visible = true
                    $0.problem = problem
                }
                if problem == .login { self.onAuthProblem?(.login) }
            }
        }
    }

    public func submitInBackground(targetId: Int64) {
        if panel.busy || panel.loading || panel.result != nil { return }
        let name = panel.collection.items.first(where: { $0.id == targetId })?.name ?? ""
        panel.background = true
        panel.visible = false
        panel.targetName = name
        submit(targetId: targetId)
    }

    public func updateDraft(_ change: (PlaylistDraft) -> PlaylistDraft) {
        if panel.busy { return }
        panel.draft = change(panel.draft)
    }

    public func createFromPicker() {
        if panel.busy { return }
        panel.request = PlaylistPanelRequest(mode: .create, songIds: panel.request?.songIds ?? [], playlistId: 0)
        panel.draft = PlaylistDraft.defaultNew
        panel.problem = nil
    }

    public func close() {
        panel.visible = false
    }

    public func finish() {
        if panel.busy { return }
        fileStore.clearPending(uid: panel.ownerId)
        pendingCommand = nil
        panel = PlaylistPanelState()
    }

    public func backToEditor() {
        if panel.busy || panel.result?.outcome != .failed { return }
        pendingCommand = nil
        fileStore.clearPending(uid: panel.ownerId)
        panel.result = nil
        panel.problem = nil
    }

    public func submit(targetId: Int64 = 0) {
        guard enabledProvider() else { return }
        if panel.busy || panel.loading || panel.result != nil || panel.ownerId <= 0 { return }
        guard let request = panel.request else { return }

        let action: PlaylistAction
        switch request.mode {
        case .add: action = .add
        case .create: action = .create
        case .edit: action = .name
        case .remove: action = .remove
        case .delete: action = .delete
        case .reorder: action = .reorder
        case .subscribe: action = .subscribe
        case .unsubscribe: action = .unsubscribe
        }

        let pid = action == .add ? (targetId > 0 ? targetId : request.playlistId) : request.playlistId
        let draft = (action == .create || action == .name) ? panel.draft : nil
        let command = PlaylistCommand(action: action, playlistId: pid, draft: draft, songIds: request.songIds)
        run(command: command, verifyOnly: false)
    }

    public func retryRead() {
        guard let pending = pendingCommand else { return }
        run(command: pending, verifyOnly: true)
    }

    private func run(command: PlaylistCommand, verifyOnly: Bool) {
        if panel.busy { return }
        accountChanged()
        if panel.request == nil || panel.ownerId <= 0 { return }
        let token = generation
        let epoch = epochProvider()
        let owner = panel.ownerId
        let credential = currentCredential.isEmpty ? (credentialProvider() ?? "") : currentCredential

        panel.busy = true
        panel.problem = nil
        panel.result = nil
        pendingCommand = command

        let box = generationBox
        let epochProv = epochProvider
        let fileStore = self.fileStore
        let gateway = gatewayFactory(credential)

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                if !verifyOnly {
                    try fileStore.persistPending(uid: owner, command: command)
                }
                let accountCurrent: @Sendable () -> Bool = {
                    box.current() == token && epochProv() == epoch
                }
                let repo = PlaylistRepository(
                    gateway: gateway,
                    accountCurrent: accountCurrent,
                    backupSnapshot: { snapshot in
                        try fileStore.backup(uid: owner, snapshot: snapshot)
                    }
                )
                let result = try verifyOnly
                    ? await repo.verify(command: command)
                    : await repo.execute(command: command)
                self.completeRun(command: command, owner: owner, token: token, epoch: epoch, result: result)
            } catch {
                if error is CancellationError { return }
                let problem = (error as? PlaylistRequestError)?.problem ?? .network
                let result = PlaylistResult(
                    outcome: .failed,
                    playlistId: command.playlistId > 0 ? command.playlistId : nil,
                    problem: problem
                )
                self.completeRun(command: command, owner: owner, token: token, epoch: epoch, result: result)
            }
        }
    }

    private func completeRun(command: PlaylistCommand, owner: Int64, token: Int64, epoch: Int, result: PlaylistResult) {
        guard current(token, epoch) else { return }
        let nextCommand = PlaylistCommand(
            action: command.action,
            playlistId: result.playlistId ?? command.playlistId,
            draft: command.draft,
            songIds: command.songIds
        )
        pendingCommand = nextCommand

        if result.outcome == .pending || result.outcome == .partial {
            try? fileStore.persistPending(uid: owner, command: nextCommand)
        } else {
            fileStore.clearPending(uid: owner)
        }

        revision &+= 1
        onRevision?(result.playlistId ?? (command.playlistId > 0 ? command.playlistId : nil))

        if result.outcome == .confirmed {
            let finished = panel
            let name = result.snapshot?.info.name ?? command.draft?.name ?? finished.targetName
            notify(kind: noticeKindFor(command.action), count: command.songIds.count, name: name, playlistId: result.playlistId)
            if command.action == .subscribe || command.action == .unsubscribe {
                applySubscription(subscribed: command.action == .subscribe, id: command.playlistId, snapshot: result.snapshot)
            }
            pendingCommand = nil
            panel = PlaylistPanelState()
        } else {
            if result.problem == .login {
                onAuthProblem?(.login)
            }
            panel.busy = false
            panel.result = result
            if let snapshot = result.snapshot { panel.snapshot = snapshot }
            if let backup = result.backupFile { panel.backupFile = backup }
            panel.visible = true
            panel.background = false
        }
    }

    private func noticeKindFor(_ action: PlaylistAction) -> PlaylistNoticeKind {
        switch action {
        case .add: return .added
        case .remove: return .removed
        case .reorder: return .reordered
        case .create: return .created
        case .delete: return .deleted
        case .subscribe: return .subscribed
        case .unsubscribe: return .unsubscribed
        default: return .saved
        }
    }

    private func notify(kind: PlaylistNoticeKind, count: Int = 0, name: String = "", playlistId: Int64? = nil) {
        noticeSerial &+= 1
        let n = PlaylistNotice(serial: noticeSerial, kind: kind, count: count, name: name, playlistId: playlistId)
        notice = n
        onNotice?(n)
    }

    public func dismissNotice(serial: Int64) {
        if notice?.serial == serial { notice = nil }
    }

    // MARK: - 批量删除（逐个完整走 备份→提交→读回；绝不用 playlist/remove）

    public func deletePlaylists(ids: [Int64]) {
        guard enabledProvider(), !ids.isEmpty, !batch.running else { return }
        accountChanged()
        if panel.busy || panel.loading {
            panel.visible = true
            return
        }
        let credential = credentialProvider() ?? ""
        let epoch = epochProvider()
        batchGeneration &+= 1
        let bToken = batchGeneration
        batch = PlaylistBatch(visible: true, running: true, total: ids.count)

        Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func failAll(_ problem: PlaylistProblem) {
                guard self.batchGeneration == bToken, self.epochProvider() == epoch else { return }
                self.batch.running = false
                self.batch.problem = problem
                self.batch.failed = self.batch.total
            }
            guard !credential.isEmpty else { failAll(.login); return }
            let gateway = self.gatewayFactory(credential)
            let uid: Int64
            do {
                uid = try await gateway.userId()
            } catch {
                uid = 0
            }
            guard uid > 0 else { failAll(.login); return }

            let epochProv = self.epochProvider
            let fileStore = self.fileStore
            let repo = PlaylistRepository(
                gateway: gateway,
                accountCurrent: { epochProv() == epoch },
                backupSnapshot: { snapshot in
                    try fileStore.backup(uid: uid, snapshot: snapshot)
                }
            )

            var deleted = 0
            var failed = 0
            var firstProblem: PlaylistProblem?
            for (index, id) in ids.enumerated() {
                if self.batchGeneration != bToken || self.epochProvider() != epoch { break }
                let result = try? await repo.execute(command: PlaylistCommand(action: .delete, playlistId: id))
                if self.batchGeneration != bToken || self.epochProvider() != epoch { break }
                if result?.outcome == .confirmed {
                    deleted += 1
                    self.revision &+= 1
                    self.onRevision?(id)
                } else {
                    failed += 1
                    if firstProblem == nil { firstProblem = result?.problem ?? .network }
                }
                self.batch.done = index + 1
                self.batch.deleted = deleted
                self.batch.failed = failed
                self.batch.problem = firstProblem
            }

            guard self.batchGeneration == bToken, self.epochProvider() == epoch else { return }
            if failed == 0 && deleted == ids.count {
                self.batch = PlaylistBatch()
                self.notify(kind: .deleted, count: deleted, playlistId: ids.count == 1 ? ids[0] : nil)
            } else {
                self.batch.running = false
            }
            self.revision &+= 1
            self.onRevision?(nil)
        }
    }

    public func dismissBatch() {
        if batch.running { return }
        batch = PlaylistBatch()
    }

    // MARK: - 收藏他人歌单状态与同步

    public func publishLibrary(ownerId: Int64, collection: PlaylistCollection) {
        guard ownerId > 0 else { return }
        library = PlaylistLibrary(ownerId: ownerId, collection: collection)
    }

    public func refreshLibrary() {
        guard enabledProvider() else { return }
        let credential = credentialProvider() ?? ""
        guard !credential.isEmpty else { return }
        let epoch = epochProvider()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let gateway = self.gatewayFactory(credential)
                let uid = try await gateway.userId()
                let collection = try await gateway.collection(userId: uid)
                guard self.epochProvider() == epoch, uid > 0 else { return }
                self.library = PlaylistLibrary(ownerId: uid, collection: collection)
            } catch {
                // 读取失败保持未知状态，不假装未收藏
            }
        }
    }

    /// true 已收藏 / false 未收藏 / nil 未知或列表未读全（界面不据此给出确定状态）。
    public func subscriptionOf(id: Int64) -> Bool? {
        guard let library else { return nil }
        if let item = library.collection.items.first(where: { $0.id == id }) {
            return !item.isOwnedBy(userId: library.ownerId)
        }
        return library.collection.complete ? false : nil
    }

    public func toggleSubscription(playlistId: Int64, hintSubscribed: Bool? = nil) {
        let state = subscriptionOf(id: playlistId) ?? hintSubscribed ?? false
        perform(PlaylistPanelRequest(mode: state ? .unsubscribe : .subscribe, playlistId: playlistId))
    }

    private func applySubscription(subscribed: Bool, id: Int64, snapshot: PlaylistSnapshot?) {
        if let lib = library {
            let rest = lib.collection.items.filter { $0.id != id }
            var items = rest
            if subscribed, let snapshot {
                var info = snapshot.info
                info.subscribed = true
                items.append(info)
            }
            library = PlaylistLibrary(ownerId: lib.ownerId, collection: PlaylistCollection(items: items, complete: lib.collection.complete))
        }
        refreshLibrary()
    }
}
