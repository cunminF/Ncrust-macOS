import XCTest
import Foundation
@testable import NcrustNetwork

final class LiveLikeTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("like-live-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func makeClient() async throws -> NcmAPIClient {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let raw = try? String(contentsOf: home.appendingPathComponent(".ncrust-macos-dev/cookie.txt"), encoding: .utf8) else {
            throw XCTSkip("缺少 ~/.ncrust-macos-dev/cookie.txt")
        }
        let cookie = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceId = (try? String(contentsOf: home.appendingPathComponent(".ncrust-macos-dev/device_id.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let client = NcmAPIClient(
            storageDirectory: tempDir.appendingPathComponent("store"),
            initialDeviceId: deviceId?.count == 32 ? deviceId : nil
        )
        await client.updateCookieForExplicitLogin(cookie)
        return client
    }

    func testLiveAntiCheatTokenFetchAndLikedIDsReadOnly() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_LIVE_TEST"] == "1" else {
            throw XCTSkip("设置 NCRUST_LIVE_TEST=1 运行红心只读 live 测试")
        }
        let client = try await makeClient()
        let token = await WatchmanTokenProvider.freshToken()
        XCTAssertNotNil(token)
        XCTAssertTrue((token?.count ?? 0) >= 64, "Watchman 真 token 应为长密文而非 32 位初始化串")
        // 连续第二次取 token 验证实例复用且每次产出新鲜 token（不要求串值绝不重复，但长度形态合法）
        let token2 = await WatchmanTokenProvider.freshToken()
        XCTAssertTrue((token2?.count ?? 0) >= 64)
        print("LIKE_LIVE_WATCHMAN_TOKEN_OK len1=\(token?.count ?? 0) len2=\(token2?.count ?? 0) (只输出长度)")

        let root = try await client.getAccountRaw()
        let account = root["account"] as? [String: Any]
        let uid = (account?["id"] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(uid, 0)

        guard let likedPid = await client.getLikedPlaylistId(uid: uid) else {
            return XCTFail("未定位到红心歌单 ID")
        }
        let detail = try await client.getPlaylistDetail(playlistId: likedPid)
        let idsResult = await client.getLikedTrackIds(uid: uid)
        guard case .success(let ids) = idsResult else {
            return XCTFail("getLikedTrackIds 失败: \(idsResult)")
        }
        XCTAssertEqual(ids.count, Set(ids).count, "红心歌单 ID 不重复")
        XCTAssertTrue(ids.allSatisfy { $0 > 0 })
        print("LIKE_LIVE_LIKED_IDS_OK likedPlaylistSpecialType=\(detail.specialType) trackCount=\(detail.trackCount) fetchedIds=\(ids.count) declaredIds=\(detail.declaredTrackIds.count)")
    }

    /// 真账号红心→取消红心「还原往返」：选一首**当前未红心**的歌，点红心确认进红心歌单，再取消红心确认回到原集合。
    /// 任何中途断言失败都会进入 catch 强制兜底发送 like=false 还原，绝不把测试歌留在已红心状态。
    func testLiveLikeThenUnlikeRoundTripRestoresExactOriginalSet() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_LIKE_ROUNDTRIP"] == "1" else {
            throw XCTSkip("设置 NCRUST_LIKE_ROUNDTRIP=1 显式开启红心往返实测（会自动还原初始未红心状态）")
        }
        let client = try await makeClient()
        let root = try await client.getAccountRaw()
        let uid = ((root["account"] as? [String: Any])?["id"] as? NSNumber)?.int64Value ?? 0
        XCTAssertGreaterThan(uid, 0)

        let beforeIds = try await client.fetchLikedTrackIdsOrThrow(uid: uid)
        let beforeSet = Set(beforeIds)

        // 从一个本人普通歌单里挑一首当前未红心的歌
        let (playlists, _) = try await client.getUserPlaylistsComplete(uid: uid, pageLimit: 100)
        let ownedNormal = playlists.filter { $0.isOwnedBy(userId: uid) && !$0.isLikedPlaylist && $0.trackCount > 0 }
        var candidateId: Int64? = nil
        var candidateName = ""
        for pl in ownedNormal.prefix(12) {
            if let detail = try? await client.getPlaylistDetail(playlistId: pl.id) {
                if let s = detail.songs.first(where: { !beforeSet.contains($0.id) && $0.id > 0 }) {
                    candidateId = s.id
                    candidateName = s.name
                    break
                }
            }
        }
        if candidateId == nil {
            // 兜底：搜索热门歌曲找一个未红心的
            let res = try await client.search(keyword: "晴天", type: 1, limit: 20)
            if let s = res.songs.first(where: { !beforeSet.contains($0.id) }) {
                candidateId = s.id
                candidateName = s.name
            }
        }
        guard let cand = candidateId else {
            throw XCTSkip("未找到当前未红心的测试候选曲")
        }
        XCTAssertFalse(beforeSet.contains(cand), "前置条件：候选曲起初未红心")

        struct RoundTripError: Error, CustomStringConvertible {
            let description: String
        }

        do {
            let likeOut = await client.likeSong(songId: cand, like: true, userId: uid)
            print("LIKE_RT step1_like id=\(cand) name=\(candidateName) code=\(likeOut.code.map(String.init) ?? "nil") readBack=\(String(describing: likeOut.confirmedByReadBack)) detail=\(likeOut.detail)")
            guard likeOut.writeAccepted, likeOut.confirmedByReadBack == true else {
                throw RoundTripError(description: "点红心未确认: \(likeOut.detail)")
            }
            let midIds = Set(try await client.fetchLikedTrackIdsOrThrow(uid: uid))
            guard midIds.contains(cand) else {
                throw RoundTripError(description: "点红心后独立读回仍不含候选曲")
            }
            guard midIds.count == beforeSet.count + 1 else {
                throw RoundTripError(description: "点红心后红心歌单数量变化异常 expected \(beforeSet.count + 1) got \(midIds.count)")
            }

            let unlikeOut = await client.likeSong(songId: cand, like: false, userId: uid)
            print("LIKE_RT step2_unlike id=\(cand) code=\(unlikeOut.code.map(String.init) ?? "nil") readBack=\(String(describing: unlikeOut.confirmedByReadBack)) detail=\(unlikeOut.detail)")
            guard unlikeOut.writeAccepted, unlikeOut.confirmedByReadBack == true else {
                throw RoundTripError(description: "取消红心未确认: \(unlikeOut.detail)")
            }
            let afterIds = Set(try await client.fetchLikedTrackIdsOrThrow(uid: uid))
            guard afterIds == beforeSet else {
                throw RoundTripError(description: "取消红心后集合与初始不完全相等（before=\(beforeSet.count) after=\(afterIds.count)）")
            }
            print("LIKE_RT_RESTORED_EXACT beforeCount=\(beforeSet.count) afterCount=\(afterIds.count) candidateStillLiked=false")
        } catch {
            // 兜底强制还原：确保候选曲回到「未红心」原状态，最多尝试 3 次（用户手动意图明确为取消）
            for attempt in 1...3 {
                let restore = await client.likeSong(songId: cand, like: false, userId: uid)
                let ids = (try? await client.fetchLikedTrackIdsOrThrow(uid: uid)).map(Set.init)
                print("LIKE_RT_CLEANUP attempt=\(attempt) code=\(restore.code.map(String.init) ?? "nil") stillLiked=\(ids.map { String($0.contains(cand)) } ?? "unknown")")
                if let ids, !ids.contains(cand) { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            throw error
        }
    }
}
