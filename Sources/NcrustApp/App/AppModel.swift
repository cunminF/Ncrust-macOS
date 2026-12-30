import AppKit
import CoreImage
import Foundation
import NcrustCore
import NcrustNetwork
import NcrustOffline
import NcrustAudioMatch
import NcrustPlaylist

enum SidebarSection: String, CaseIterable, Identifiable, Hashable {
    case home
    case search
    case downloads
    case audioMatch
    case library
    case liked

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "发现首页"
        case .search: return "搜索"
        case .downloads: return "离线下载"
        case .audioMatch: return "听歌识曲"
        case .library: return "我的音乐库"
        case .liked: return "我喜欢的音乐"
        }
    }

    var icon: String {
        switch self {
        case .home: return "sparkles"
        case .search: return "magnifyingglass"
        case .downloads: return "arrow.down.circle"
        case .audioMatch: return "waveform.badge.magnifyingglass"
        case .library: return "music.note.list"
        case .liked: return "heart"
        }
    }
}

enum AppRoute: Hashable {
    case playlist(PlaylistSummary)
    case album(Int64)
    case artist(Int64)
}

enum LoginTab: String, CaseIterable, Hashable {
    case qr = "扫码登录"
    case cookie = "Cookie 登录"
}

@MainActor
@Observable
final class AppModel {
    let client: NcmAPIClient
    let persistence: AppPersistence
    let player: PlayerEngine
    let offline: DownloadManager
    let audioMatch: AudioMatchSessionModel
    let playlistManager: PlaylistManagerModel
    var playlistConfirm: PlaylistConfirmPrompt?

    var settings: AppSettings {
        didSet {
            settings.save(to: persistence.url(for: "app_settings.json"))
            if abs(player.volume - settings.volume) > 0.001 {
                player.volume = settings.volume
            }
            if !settings.playlistManagementEnabled {
                playlistManager.close()
                playlistManager.dismissBatch()
            } else if settings.playlistManagementEnabled && !oldValue.playlistManagementEnabled {
                playlistManager.refreshLibrary()
            }
        }
    }

    var sessionState: SessionState = .unknown
    var likedIds: Set<Int64>
    var pendingLikes: [Int64: Bool]
    var pendingLikeOwnerUid: Int64?
    var likeSyncBusy = false
    var lastLikeSyncIssue: String?

    /// 测试注入点（默认 nil 走真实 NcmAPIClient）。
    @ObservationIgnored var likeWriterForTesting: ((Int64, Bool, Int64?) async -> LikeWriteOutcome)?
    @ObservationIgnored var likedIdsReaderForTesting: ((Int64) async -> LikedIDsResult)?
    @ObservationIgnored var likeReadBackDelayForTesting: UInt64?
    @ObservationIgnored private var autoAttemptedLikeKeys = Set<String>()
    @ObservationIgnored private var likeManualForceRequested = false
    var userPlaylists: [PlaylistSummary] = []
    var subscribedAlbums: [AlbumSummary] = []
    var libraryLoaded = false

    var loginSheetPresented = false
    var loginTab: LoginTab = .qr

    var sidebarSelection: SidebarSection = .home
    var detailPath: [AppRoute] = []
    var inspectorPresented = false
    var playerExpanded = false

    let home = HomeModel()
    let search = SearchModel()

    // MARK: - 扫码与 Cookie 登录状态

    var qrImage: NSImage?
    var qrUnikey: String?
    var qrStatusMessage = "正在准备二维码…"
    var isQRLoading = false
    @ObservationIgnored private var qrPollTask: Task<Void, Never>?
    @ObservationIgnored private var qrGeneration = 0

    var cookieInput = ""
    var isCookieLoginBusy = false
    var cookieLoginError: String?

    // MARK: - 离线支持绑定（M3 集成后由启动代码调用一次）

    @ObservationIgnored var localPlaybackLookup: (@Sendable (Int64) -> URL?)?
    @ObservationIgnored var localCoverLookupById: (@Sendable (Int64) -> URL?)?
    @ObservationIgnored var markLocalPlaybackBroken: ((Int64) -> Void)?

    @ObservationIgnored private var sessionCheckTask: Task<Void, Never>?
    @ObservationIgnored private var lastExpiryRecheckAt: Date = .distantPast
    @ObservationIgnored private var pendingLikeWorkerTask: Task<Void, Never>?
    @ObservationIgnored private var didBootstrap = false

    init(client: NcmAPIClient = NcmAPIClient(), persistence: AppPersistence = AppPersistence()) {
        self.client = client
        self.persistence = persistence
        let loadedSettings = AppSettings.load(from: persistence.url(for: "app_settings.json"))
        self.settings = loadedSettings
        self.likedIds = persistence.loadLikedIds()
        let loadedPending = persistence.loadPendingLikes()
        self.pendingLikes = loadedPending.items
        self.pendingLikeOwnerUid = loadedPending.ownerUid

        let engine = PlayerEngine(client: client, persistence: persistence)
        self.player = engine
        let dm = DownloadManager(client: client)
        self.offline = dm
        self.audioMatch = AudioMatchSessionModel(client: client)
        self.playlistManager = PlaylistManagerModel(
            client: client,
            baseDirectory: persistence.directory,
            enabledProvider: { false }
        )
        engine.volume = loadedSettings.volume
        engine.settingsProvider = { [weak self] in self?.settings ?? AppSettings() }
        engine.sessionValidProvider = { [weak self] in self?.sessionState.isValid ?? false }
        engine.localCoverLookup = { [weak self] songId in
            guard let lookup = self?.localCoverLookupById else { return nil }
            return lookup(songId)
        }
        engine.onLocalPlaybackError = { [weak self] songId in
            self?.markLocalPlaybackBroken?(songId)
        }
        engine.onVolumeChanged = { [weak self] v in
            guard let self, abs(self.settings.volume - v) > 0.001 else { return }
            self.settings.volume = v
        }
        engine.onQualityPreferenceChanged = { [weak self] idx in
            self?.settings.qualityIndex = idx
        }
        bindOfflinePlayback(
            localLookup: { songId in dm.localFileURL(for: songId) },
            localCoverLookup: { songId in dm.localCoverURL(for: songId) },
            onLocalPlaybackError: { songId in
                Task { @MainActor in dm.markLocalPlaybackError(songId: songId) }
            }
        )

        playlistManager.enabledProvider = { [weak self] in self?.settings.playlistManagementEnabled ?? false }
        playlistManager.onAuthProblem = { [weak self] problem in
            guard problem == .login else { return }
            self?.reportBusinessCodeIfAuthError(301)
        }
        playlistManager.onRevision = { [weak self] playlistId in
            guard let self else { return }
            if let playlistId {
                DetailMemoryCache.shared.invalidatePlaylist(id: playlistId)
            }
            Task { [weak self] in
                guard let self else { return }
                await self.refreshPlaylistsAndAlbums()
            }
        }
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.offline.stopAllForAppTermination()
                self.audioMatch.cancelMatch()
                self.player.prepareSessionForTermination()
            }
        }

        NotificationCenter.default.addObserver(
            forName: .ncrustToggleLikeFromMediaKey,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let songId = note.object as? Int64 else { return }
            Task { @MainActor in
                guard let self else { return }
                if let song = self.player.currentSong, song.id == songId {
                    self.toggleLike(song: song)
                }
            }
        }

        player.restoreSessionIfPresent()
        Task { [weak self] in
            guard let self else { return }
            await self.refreshSession(force: true)
            self.home.loadIfNeeded(app: self)
        }
        Task { [weak self] in
            await self?.processPendingLikes()
        }
    }

    // MARK: - 本地优先取链接入

    func bindOfflinePlayback(
        localLookup: @escaping @Sendable (Int64) -> URL?,
        localCoverLookup: @escaping @Sendable (Int64) -> URL?,
        onLocalPlaybackError: @escaping @Sendable (Int64) -> Void
    ) {
        localPlaybackLookup = localLookup
        localCoverLookupById = localCoverLookup
        markLocalPlaybackBroken = { songId in
            onLocalPlaybackError(songId)
        }
        player.localCoverLookup = localCoverLookup
        Task { [client] in
            await client.setLocalPlaybackProvider { songId in
                localLookup(songId)
            }
        }
        player.refreshNowPlaying()
    }

    // MARK: - 会话判定与复核（严格对齐 SessionMonitor：绝不在失效时自动清 Cookie）

    func refreshSession(force: Bool = false) async {
        let now = Date()
        if !force, now.timeIntervalSince(lastSessionCheckStart) < 30 * 60 {
            return
        }
        if sessionCheckTask != nil {
            await sessionCheckTask?.value
            return
        }
        lastSessionCheckStart = now

        let task = Task { [weak self] in
            guard let self else { return }
            await self.performSessionCheck()
        }
        sessionCheckTask = task
        await task.value
        sessionCheckTask = nil
    }

    @ObservationIgnored private var lastSessionCheckStart: Date = .distantPast

    private func performSessionCheck() async {
        let hasCred = client.cookieSession.hasLoginCredential
        let wasLogged = client.cookieSession.wasLoggedIn

        guard hasCred || wasLogged else {
            sessionState = .loggedOut
            userPlaylists = []
            subscribedAlbums = []
            libraryLoaded = false
            playlistManager.accountChanged()
            return
        }
        guard hasCred else {
            sessionState = .expired
            return
        }

        let epochBefore = client.sessionEpoch()
        let accountRaw = try? await client.getAccountRaw()
        guard client.sessionEpoch() == epochBefore else { return }

        let accountCode: Int? = (accountRaw?["code"] as? NSNumber)?.intValue
        let otherApiCode: Int? = (accountCode == 301) ? 301 : nil
        let derived = deriveSession(
            hasCookie: hasCred || wasLogged,
            accountGet: accountRaw,
            otherApiCode: otherApiCode
        )

        switch derived {
        case .valid(let userId, _, _, _):
            var vip: VipState = .unknown
            if let vipRaw = try? await client.getVipInfoRaw(userId: userId),
               client.sessionEpoch() == epochBefore {
                vip = deriveVip(vipRaw)
            }
            guard client.sessionEpoch() == epochBefore else { return }
            sessionState = derived.updatingVip(vip)
            let profile = UserProfileInfo(
                userId: userId,
                nickname: sessionState.nickname ?? "",
                avatarUrl: sessionState.avatarUrl ?? ""
            )
            persistence.saveCachedProfile(profile)
            bindPendingLikesToAccountIfNeeded(uid: userId)
            playlistManager.accountChanged()
            if settings.playlistManagementEnabled {
                playlistManager.refreshLibrary()
            }
            await reloadLibraryFromCloud(uid: userId)
        case .unknown:
            // 网络失败 / 非 200：维持上一个已知状态（绝不因一次抖动误报失效）
            break
        case .expired, .loggedOut:
            // 只翻状态显示横幅，保留 Cookie 供后续复核自动恢复（issue #45）
            sessionState = .expired
        }
    }

    func reportBusinessCodeIfAuthError(_ code: Int?) {
        guard code == 301 else { return }
        markSessionExpiredAndScheduleRecheck()
    }

    private func markSessionExpiredAndScheduleRecheck() {
        if sessionState != .expired {
            sessionState = .expired
        }
        let now = Date()
        guard now.timeIntervalSince(lastExpiryRecheckAt) >= 60 else { return }
        guard client.cookieSession.hasLoginCredential else { return }
        lastExpiryRecheckAt = now
        Task { [weak self] in
            guard let self else { return }
            await self.refreshSession(force: true)
        }
    }

    func noteCaughtError(_ error: Error) {
        if let apiErr = error as? NcmAPIError, case .businessCode(301, _) = apiErr {
            markSessionExpiredAndScheduleRecheck()
        }
    }

    // MARK: - 收藏库读取与合并

    func reloadLibraryFromCloud(uid: Int64) async {
        let epoch = client.sessionEpoch()

        async let playlistsReq = try? client.getUserPlaylistsComplete(uid: uid, pageLimit: 100)
        async let albumsReq = try? client.getAllSubscribedAlbums()
        async let likedReq = client.getLikedTrackIds(uid: uid)

        let (plResult, alResult, lkResult) = await (playlistsReq, albumsReq, likedReq)
        guard client.sessionEpoch() == epoch, sessionState.isValid else { return }

        if let (pls, complete) = plResult {
            userPlaylists = pls
            libraryLoaded = complete
        }
        if let al = alResult {
            subscribedAlbums = al
        }
        if case .success(let cloudIds) = lkResult {
            // 云端快照只合并属于当前账号的待同步意图（PendingLikeWrites 合并规则）
            if pendingLikeOwnerUid == nil || pendingLikeOwnerUid == uid {
                var merged = Set(cloudIds)
                for (id, desired) in pendingLikes {
                    if desired { merged.insert(id) } else { merged.remove(id) }
                }
                likedIds = merged
                persistence.saveLikedIds(merged)
            }
        }
        // .failure 绝不覆盖本地 likedIds（防抖动清空收藏缓存）

        await processPendingLikes(force: true)
    }

    // MARK: - 红心（喜欢）写入：仅 xeapi，pending 先落盘，只有当前意图自己的读回确认才能清除

    func isLiked(_ songId: Int64) -> Bool { likedIds.contains(songId) }

    var pendingLikeCount: Int { pendingLikes.count }

    func isLikePending(_ songId: Int64) -> Bool { pendingLikes[songId] != nil }

    /// 红心歌单（「我喜欢的音乐」）定位：优先 specialType == 5，再精确名称。
    var canonicalLikedPlaylistId: Int64? {
        userPlaylists.first(where: { $0.specialType == 5 })?.id
            ?? userPlaylists.first(where: { $0.name == "我喜欢的音乐" })?.id
            ?? userPlaylists.first(where: { $0.isLikedPlaylist })?.id
    }

    func isLikedPlaylist(detailId: Int64, specialType: Int) -> Bool {
        specialType == 5 || detailId == canonicalLikedPlaylistId
    }

    private func bindPendingLikesToAccountIfNeeded(uid: Int64) {
        guard !pendingLikes.isEmpty || pendingLikeOwnerUid != nil else { return }
        if let owner = pendingLikeOwnerUid, owner != uid {
            // 其他账号遗留的待同步意图绝不写入当前账号
            pendingLikes = [:]
            pendingLikeOwnerUid = nil
            lastLikeSyncIssue = nil
            persistence.savePendingLikes([:], ownerUid: nil)
            return
        }
        if pendingLikeOwnerUid == nil, !pendingLikes.isEmpty {
            pendingLikeOwnerUid = uid
            persistence.savePendingLikes(pendingLikes, ownerUid: uid)
        }
    }

    func toggleLike(song: Song) {
        setLike(song: song, like: !likedIds.contains(song.id))
    }

    func setLike(song: Song, like: Bool) {
        guard client.cookieSession.hasLoginCredential else {
            player.showNotice("请先登录后再设置红心")
            loginSheetPresented = true
            return
        }
        guard sessionState.stateName != "logged-out" else {
            player.showNotice("请先登录后再设置红心")
            loginSheetPresented = true
            return
        }

        let songId = song.id
        if let owner = pendingLikeOwnerUid, let uid = sessionState.userId, owner != uid {
            // 切到新账号后旧 pending 作废
            pendingLikes = [:]
            pendingLikeOwnerUid = uid
        }
        if pendingLikeOwnerUid == nil {
            pendingLikeOwnerUid = sessionState.userId
        }

        // 乐观更新展示；只有云端读回确认才清除 pending
        if like {
            likedIds.insert(songId)
        } else {
            likedIds.remove(songId)
        }
        persistence.saveLikedIds(likedIds)

        pendingLikes[songId] = like
        lastLikeSyncIssue = nil
        persistence.savePendingLikes(pendingLikes, ownerUid: pendingLikeOwnerUid)

        Task { [weak self] in
            await self?.processPendingLikes(force: false)
        }
    }

    /// 用户手动触发重试所有待同步红心（重试方向只取 pendingLikes 里记的期望状态，不从本地分页反推）。
    func retryPendingLikes() {
        guard !pendingLikes.isEmpty else { return }
        lastLikeSyncIssue = nil
        Task { [weak self] in
            await self?.processPendingLikes(force: true)
        }
    }

    private func likeAttemptKey(uid: Int64, songId: Int64, desired: Bool) -> String {
        "\(uid)|\(songId)|\(desired ? 1 : 0)"
    }

    func processPendingLikes(force: Bool = false) async {
        if likeSyncBusy {
            if force {
                // 正在跑的 worker 继续循环时会读到已解锁键，避免另起并发循环重复写
                likeManualForceRequested = true
            }
            return
        }
        guard client.cookieSession.hasLoginCredential else { return }
        guard let uid = sessionState.userId, uid > 0, sessionState.stateName != "logged-out" else { return }

        if let owner = pendingLikeOwnerUid, owner != uid {
            pendingLikes = [:]
            pendingLikeOwnerUid = nil
            persistence.savePendingLikes([:], ownerUid: nil)
            return
        }
        if pendingLikes.isEmpty { return }
        if pendingLikeOwnerUid == nil {
            pendingLikeOwnerUid = uid
            persistence.savePendingLikes(pendingLikes, ownerUid: uid)
        }

        likeSyncBusy = true
        defer { likeSyncBusy = false }

        // 同一 (uid, songId, desired) 意图自动触发时只写一次：网络未知或失败绝不因连发任务自动重放。
        // 手动重试（force）可给当前 pending 意图各一次新机会；本地 passAttempted 再锁每轮至多一次。
        // 只有「当前 pending 仍等于该 desired」且「读回确认一致」才清 pending。
        if force {
            for key in pendingLikes.keys {
                for d in [true, false] {
                    autoAttemptedLikeKeys.remove(likeAttemptKey(uid: uid, songId: key, desired: d))
                }
            }
        }
        var passAttempted = Set<String>()
        var unconfirmedCount = 0
        var lastDetail = ""
        var anyNotSubmitted = false
        var sawLoginInvalid = false

        while !Task.isCancelled, client.cookieSession.hasLoginCredential {
            if likeManualForceRequested {
                likeManualForceRequested = false
                for key in pendingLikes.keys {
                    autoAttemptedLikeKeys.remove(likeAttemptKey(uid: uid, songId: key, desired: pendingLikes[key] == true))
                }
            }
            let batch = pendingLikes.sorted { $0.key < $1.key }
            guard let next = batch.first(where: {
                let k = likeAttemptKey(uid: uid, songId: $0.key, desired: $0.value)
                return !passAttempted.contains(k) && !autoAttemptedLikeKeys.contains(k)
            }) else {
                break
            }
            let (songId, desired) = next
            let attemptKey = likeAttemptKey(uid: uid, songId: songId, desired: desired)
            passAttempted.insert(attemptKey)
            autoAttemptedLikeKeys.insert(attemptKey)

            guard pendingLikes[songId] == desired else { continue }
            let epochBefore = client.sessionEpoch()

            let outcome: LikeWriteOutcome
            if let writer = likeWriterForTesting {
                outcome = await writer(songId, desired, uid)
            } else {
                outcome = await client.likeSong(songId: songId, like: desired, userId: uid)
            }

            guard client.sessionEpoch() == epochBefore, !Task.isCancelled else { return }
            if outcome.code == 301 { sawLoginInvalid = true }

            // 等待期间用户又点了反向/重复操作：旧结果不得清除或覆盖新意图
            guard pendingLikes[songId] == desired else { continue }

            if outcome.confirmedByReadBack == true {
                pendingLikes.removeValue(forKey: songId)
                persistence.savePendingLikes(pendingLikes, ownerUid: pendingLikeOwnerUid)
                if desired { likedIds.insert(songId) } else { likedIds.remove(songId) }
                persistence.saveLikedIds(likedIds)
                continue
            }

            // 服务端已受理（200/502）但首次读回暂未同步：只做一次「只读」延迟复核，绝不重写。
            if outcome.writeAccepted {
                try? await Task.sleep(nanoseconds: likeReadBackDelayForTesting ?? 1_500_000_000)
                guard !Task.isCancelled, client.sessionEpoch() == epochBefore else { return }
                guard pendingLikes[songId] == desired else { continue }

                let readResult: LikedIDsResult
                if let reader = likedIdsReaderForTesting {
                    readResult = await reader(uid)
                } else {
                    readResult = await client.getLikedTrackIds(uid: uid)
                }
                if case .success(let ids) = readResult,
                   ids.contains(songId) == desired,
                   pendingLikes[songId] == desired,
                   client.sessionEpoch() == epochBefore {
                    pendingLikes.removeValue(forKey: songId)
                    persistence.savePendingLikes(pendingLikes, ownerUid: pendingLikeOwnerUid)
                    if desired { likedIds.insert(songId) } else { likedIds.remove(songId) }
                    persistence.saveLikedIds(likedIds)
                    continue
                }
            }

            unconfirmedCount += 1
            lastDetail = outcome.detail
            if !outcome.submitted { anyNotSubmitted = true }
            // 仍保持 desired 意图在 pendingLikes 中并持久化（期望方向以 pending 表为唯一真源）
            persistence.savePendingLikes(pendingLikes, ownerUid: pendingLikeOwnerUid)
        }

        if sawLoginInvalid {
            reportBusinessCodeIfAuthError(301)
        }
        if unconfirmedCount > 0 {
            if anyNotSubmitted {
                let msg = "\(unconfirmedCount) 首红心暂未提交（\(lastDetail)），已保留待同步，可在红心歌单页或设置中手动重试"
                lastLikeSyncIssue = msg
                player.showNotice(msg)
            } else {
                let msg = "保留 \(unconfirmedCount) 首红心待云端确认（\(lastDetail)），不会自动重放或走老通道；可稍后手动重试"
                lastLikeSyncIssue = msg
                player.showNotice(msg)
            }
        }
    }

    // MARK: - 歌单与收藏专辑刷新

    func refreshPlaylistsAndAlbums() async {
        guard let uid = sessionState.userId, sessionState.isValid else { return }
        if let (pls, complete) = try? await client.getUserPlaylistsComplete(uid: uid, pageLimit: 100) {
            userPlaylists = pls
            libraryLoaded = complete
        }
        if let albums = try? await client.getAllSubscribedAlbums() {
            subscribedAlbums = albums
        }
    }

    // MARK: - 扫码登录

    func startQRLogin() {
        qrGeneration += 1
        let generation = qrGeneration
        qrPollTask?.cancel()
        isQRLoading = true
        qrStatusMessage = "正在向网易服务器申请二维码…"
        cookieLoginError = nil

        qrPollTask = Task { [weak self] in
            guard let self else { return }
            await self.runQRLoginFlow(generation: generation)
        }
    }

    private func runQRLoginFlow(generation: Int) async {
        do {
            let qr = try await client.getLoginQRKey()
            guard generation == qrGeneration, !Task.isCancelled else { return }
            qrUnikey = qr.unikey
            qrImage = Self.renderQRCode(from: qr.qrContent)
            qrStatusMessage = "请用手机「网易云音乐」App 扫码"
            isQRLoading = false

            // 对齐安卓：每 2 秒轮询，最多 150 次
            for _ in 0..<150 {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                guard generation == qrGeneration, !Task.isCancelled else { return }

                let result: (code: Int, cookie: String?)
                do {
                    result = try await client.checkLoginQR(key: qr.unikey)
                } catch {
                    continue
                }
                guard generation == qrGeneration, !Task.isCancelled else { return }

                switch result.code {
                case 800:
                    qrStatusMessage = "二维码已过期，正在自动刷新…"
                    // 循环结束后重新申请（重新生成一代二维码）
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    guard generation == qrGeneration, !Task.isCancelled else { return }
                    startQRLogin()
                    return
                case 801:
                    qrStatusMessage = "等待扫码（请用网易云音乐 App 扫一扫）"
                case 802:
                    qrStatusMessage = "已扫码，请在手机上点击「确认登录」"
                case 803:
                    guard let cookie = result.cookie, CookieJar.hasLoginCredential(cookie) else {
                        qrStatusMessage = "手机已确认，但服务端未返回登录凭证，请刷新重试"
                        return
                    }
                    qrStatusMessage = "正在验证登录状态…"
                    var check = await client.validateSession(cookie: cookie)
                    var retries = 0
                    while check == .unknown, retries < 2 {
                        retries += 1
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        guard generation == qrGeneration, !Task.isCancelled else { return }
                        check = await client.validateSession(cookie: cookie)
                    }
                    guard generation == qrGeneration, !Task.isCancelled else { return }
                    switch check {
                    case .valid:
                        await client.updateCookieForExplicitLogin(cookie)
                        sessionState = .unknown
                        await refreshSession(force: true)
                        qrStatusMessage = "登录成功"
                        loginSheetPresented = false
                        qrUnikey = nil
                        return
                    case .invalid:
                        qrStatusMessage = "服务端未认可该会话，请刷新二维码重试"
                        return
                    case .unknown:
                        qrStatusMessage = "网络异常，暂时无法验证登录态，请点击「刷新二维码」重试"
                        return
                    }
                default:
                    qrStatusMessage = "二维码状态异常（code=\(result.code)），请刷新重试"
                    return
                }
            }
            qrStatusMessage = "二维码长时间未确认已超时，请点击刷新"
        } catch {
            guard generation == qrGeneration else { return }
            isQRLoading = false
            qrStatusMessage = "二维码获取失败：\(error.localizedDescription)"
        }
    }

    func stopQRLogin() {
        qrGeneration += 1
        qrPollTask?.cancel()
        qrPollTask = nil
        isQRLoading = false
    }

    private static func renderQRCode(from text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    // MARK: - Cookie 登录与退出

    func submitCookieLogin() {
        let candidate = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CookieJar.hasLoginCredential(candidate) else {
            cookieLoginError = "Cookie 中缺少非空 MUSIC_U，请检查后重新粘贴"
            return
        }
        isCookieLoginBusy = true
        cookieLoginError = nil
        Task { [weak self] in
            guard let self else { return }
            let check = await self.client.validateSession(cookie: candidate)
            self.isCookieLoginBusy = false
            switch check {
            case .valid:
                await self.client.updateCookieForExplicitLogin(candidate)
                self.cookieInput = ""
                self.sessionState = .unknown
                await self.refreshSession(force: true)
                self.loginSheetPresented = false
            case .invalid:
                self.cookieLoginError = "该 Cookie 已失效（account/get 返回无登录账号）"
            case .unknown:
                self.cookieLoginError = "网络异常，暂时无法验证 Cookie（未覆盖现有登录态），请重试"
            }
        }
    }

    func logout() {
        Task { [weak self] in
            guard let self else { return }
            stopQRLogin()
            await self.client.logout()
            self.sessionState = .loggedOut
            self.userPlaylists = []
            self.subscribedAlbums = []
            self.libraryLoaded = false
            self.likedIds = []
            self.persistence.saveLikedIds([])
            self.pendingLikes = [:]
            self.pendingLikeOwnerUid = nil
            self.lastLikeSyncIssue = nil
            self.persistence.savePendingLikes([:], ownerUid: nil)
            self.persistence.saveCachedProfile(nil)
            self.playlistManager.accountChanged()
            self.playlistManager.close()
            self.playlistConfirm = nil
            self.player.showNotice("已退出登录")
        }
    }
}
