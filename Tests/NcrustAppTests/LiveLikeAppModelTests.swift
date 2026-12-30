import XCTest
import Foundation
import NcrustCore
import NcrustNetwork
@testable import NcrustApp

@MainActor
final class LiveLikeAppModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("like-app-live-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    private func readLikedIds(_ client: NcmAPIClient, uid: Int64) async throws -> [Int64] {
        let r = await client.getLikedTrackIds(uid: uid)
        if case .success(let ids) = r { return ids }
        throw NSError(domain: "LikeReadBack", code: -1)
    }

    private func waitUntil(timeout: TimeInterval = 25, _ cond: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return cond()
    }

    /// 直接走 AppModel.setLike 公共 UI 入口对未红心歌曲点红心并再取消红心，全程验证 pending 清除与真实云端一致，最终精确还原。
    func testLiveAppModelSetLikeAndUnlikeThroughRealSyncWorkerRestoresLikedPlaylist() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_LIKE_ROUNDTRIP"] == "1" else {
            throw XCTSkip("设置 NCRUST_LIKE_ROUNDTRIP=1 显式开启 AppModel 红心往返实测")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cookie = try String(contentsOf: home.appendingPathComponent(".ncrust-macos-dev/cookie.txt"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceId = (try? String(contentsOf: home.appendingPathComponent(".ncrust-macos-dev/device_id.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let client = NcmAPIClient(
            storageDirectory: tempRoot.appendingPathComponent("store"),
            initialDeviceId: deviceId?.count == 32 ? deviceId : nil
        )
        await client.updateCookieForExplicitLogin(cookie)
        let persistence = AppPersistence(directory: tempRoot.appendingPathComponent("persist"))
        let app = AppModel(client: client, persistence: persistence)

        let root = try await client.getAccountRaw()
        let uid = ((root["account"] as? [String: Any])?["id"] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(uid, 0)
        app.sessionState = .valid(userId: uid, nickname: "live", avatarUrl: "", vip: .unknown)

        let beforeIds = Set(try await readLikedIds(client, uid: uid))
        app.likedIds = beforeIds

        let (playlists, _) = try await client.getUserPlaylistsComplete(uid: uid, pageLimit: 100)
        var candidate: Song? = nil
        for pl in playlists.filter({ $0.isOwnedBy(userId: uid) && !$0.isLikedPlaylist && $0.trackCount > 0 }).prefix(12) {
            if let detail = try? await client.getPlaylistDetail(playlistId: pl.id),
               let s = detail.songs.first(where: { !beforeIds.contains($0.id) && $0.id > 0 }) {
                candidate = s
                break
            }
        }
        guard let cand = candidate else {
            throw XCTSkip("未找到未红心的候选曲")
        }
        XCTAssertFalse(beforeIds.contains(cand.id))



        do {
            app.setLike(song: cand, like: true)
            let ok1 = await waitUntil { app.pendingLikes.isEmpty && !app.likeSyncBusy }
            guard ok1 else {
                throw NSError(domain: "LiveLikeAppModel", code: 1, userInfo: [NSLocalizedDescriptionKey: "点红心后 25s 内未完成同步确认: \(app.lastLikeSyncIssue ?? "nil")"])
            }
            XCTAssertTrue(app.isLiked(cand.id), "AppModel likedIds 应为已红心")
            XCTAssertFalse(app.isLikePending(cand.id))
            let cloudAfterLike = Set(try await readLikedIds(client, uid: uid))
            guard cloudAfterLike == beforeIds.union([cand.id]) else {
                throw NSError(domain: "LiveLikeAppModel", code: 2, userInfo: [NSLocalizedDescriptionKey: "云端红心集合与预期不符"])
            }
            print("APP_LIKE_RT_STEP1_OK song=\(cand.name) liked=true count=\(cloudAfterLike.count) pendingEmpty=true")

            app.setLike(song: cand, like: false)
            let ok2 = await waitUntil { app.pendingLikes.isEmpty && !app.likeSyncBusy }
            guard ok2 else {
                throw NSError(domain: "LiveLikeAppModel", code: 3, userInfo: [NSLocalizedDescriptionKey: "取消红心后 25s 内未完成同步确认: \(app.lastLikeSyncIssue ?? "nil")"])
            }
            XCTAssertFalse(app.isLiked(cand.id), "取消后 AppModel likedIds 应为未红心")
            let cloudAfterUnlike = Set(try await readLikedIds(client, uid: uid))
            guard cloudAfterUnlike == beforeIds else {
                throw NSError(domain: "LiveLikeAppModel", code: 4, userInfo: [NSLocalizedDescriptionKey: "取消后云端集合与初始不一致"])
            }
            print("APP_LIKE_RT_STEP2_OK song=\(cand.name) liked=false count=\(cloudAfterUnlike.count) restoredExact=true")
        } catch {
            // 强制兜底取消候选曲红心还原初始未红心状态
            for _ in 0..<3 {
                app.setLike(song: cand, like: false)
                _ = await waitUntil(timeout: 20) { app.pendingLikes.isEmpty && !app.likeSyncBusy }
                if let ids = try? await readLikedIds(client, uid: uid), !ids.contains(cand.id) { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            throw error
        }
    }
}
