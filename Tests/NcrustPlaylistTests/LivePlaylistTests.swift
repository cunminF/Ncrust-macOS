import XCTest
import Foundation
import NcrustCore
import NcrustNetwork
@testable import NcrustPlaylist

final class LivePlaylistTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pl-live-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    private func loadDevCredential() throws -> (cookie: String, deviceId: String?) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cookieURL = home.appendingPathComponent(".ncrust-macos-dev/cookie.txt")
        guard let raw = try? String(contentsOf: cookieURL, encoding: .utf8) else {
            throw XCTSkip("缺少 ~/.ncrust-macos-dev/cookie.txt，跳过歌单真实服务器测试")
        }
        let cookie = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cookie.isEmpty else { throw XCTSkip("cookie.txt 为空") }
        let deviceId = (try? String(contentsOf: home.appendingPathComponent(".ncrust-macos-dev/device_id.txt"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cookie, deviceId?.count == 32 ? deviceId : nil)
    }

    private func makeGateway() async throws -> (NetworkPlaylistGateway, NcmAPIClient) {
        let cred = try loadDevCredential()
        let client = NcmAPIClient(storageDirectory: tempDir.appendingPathComponent("store"), initialDeviceId: cred.deviceId)
        await client.updateCookieForExplicitLogin(cred.cookie)
        let gw = NetworkPlaylistGateway(client: client, credential: cred.cookie)
        return (gw, client)
    }

    func testLiveGatewayUserIdCollectionAndSnapshotMatchOfficialReads() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["NCRUST_LIVE_TEST"] == "1" else {
            throw XCTSkip("设置 NCRUST_LIVE_TEST=1 运行歌单真实服务器只读集成测试")
        }
        let (gw, client) = try await makeGateway()
        let uid = try await gw.userId()
        XCTAssertGreaterThan(uid, 0)

        let col = try await gw.collection(userId: uid)
        XCTAssertTrue(col.complete, "本人歌单列表应分页完整读取")
        let (official, officialComplete) = try await client.getUserPlaylistsComplete(uid: uid, pageLimit: 100)
        XCTAssertTrue(officialComplete)
        let ownedOfficial = Set(official.filter { $0.isOwnedBy(userId: uid) }.map(\.id))
        let ownedGw = Set(col.items.filter { $0.isOwnedBy(userId: uid) }.map(\.id))
        XCTAssertEqual(ownedGw, ownedOfficial, "NetworkPlaylistGateway 筛选出的本人普通歌单应与官方完整列表一致")

        // 挑一个非红心、本人、有曲目、公开的普通歌单做快照比对（只读）
        let candidates = col.items.filter { $0.isOwnedBy(userId: uid) && $0.trackCount > 0 && !$0.isLikedPlaylist }
        guard let target = candidates.first else {
            throw XCTSkip("账号下没有可用的本人普通非空歌单样本")
        }
        let snap = try await gw.snapshot(id: target.id)
        XCTAssertEqual(snap.info.id, target.id)
        XCTAssertTrue(snap.info.isOwnedBy(userId: uid))
        XCTAssertTrue(snap.idsComplete, "trackIds 数组长度与 trackCount 一致且无重复")
        XCTAssertEqual(snap.trackIds.count, snap.info.trackCount)

        let detail = try await client.getPlaylistDetail(playlistId: target.id)
        XCTAssertEqual(detail.declaredTrackIds, snap.trackIds, "写前快照 trackIds 顺序与详情完整 trackIds 完全一致")
        print("PL_LIVE_READ_OK uid_match=true owned_playlists=\(ownedGw.count) sample_tracks=\(snap.trackIds.count)")
    }

    /// 净零真实写入探针：直接调用 gateway.write 发真实 eapi 写请求，但每次只把字段设为**当前已有值**
    /// （add 已在歌单内的曲目、同名、同简介、同隐私），写后读回断言内容与顺序完全未变。
    /// 仅由 NCRUST_PL_NETZERO_PROBE=1 显式开启，普通测试与 NCRUST_LIVE_TEST=1 均不触发。
    func testLiveNetZeroWriteProbePreservesAccountState() async throws {
        guard ProcessInfo.processInfo.environment["NCRUST_PL_NETZERO_PROBE"] == "1" else {
            throw XCTSkip("设置 NCRUST_PL_NETZERO_PROBE=1 显式开启净零写入探针")
        }
        let (gw, client) = try await makeGateway()
        let uid = try await gw.userId()
        let col = try await gw.collection(userId: uid)
        XCTAssertTrue(col.complete)

        let candidates = col.items.filter {
            $0.isOwnedBy(userId: uid) && !$0.isLikedPlaylist && $0.trackCount >= 1 && $0.trackCount <= 1000 && ($0.privacy == 0 || $0.privacy == 10)
        }
        guard let target = candidates.first else {
            throw XCTSkip("没有适合的本人普通歌单做净零探针")
        }

        let before = try await gw.snapshot(id: target.id)
        XCTAssertTrue(before.idsComplete, "目标歌单 ID 快照必须完整，否则不做任何探针")
        XCTAssertFalse(before.trackIds.isEmpty)
        let existingTrackId = before.trackIds[0]
        let beforePrivacy = before.info.privacy == 10 ? 10 : 0
        let beforeName = before.info.name
        let beforeDesc = before.description

        func assertUnchanged(_ label: String, _ stage: String) async throws {
            let after = try await gw.snapshot(id: target.id)
            XCTAssertTrue(after.idsComplete, "\(label) 后快照仍完整")
            XCTAssertEqual(after.trackIds, before.trackIds, "\(label) 后曲目 ID 顺序与数量完全未变 (\(stage))")
            XCTAssertEqual(after.info.name, beforeName, "\(label) 后名称未变 (\(stage))")
            XCTAssertEqual(after.description, beforeDesc, "\(label) 后简介未变 (\(stage))")
            XCTAssertEqual(after.info.privacy, before.info.privacy, "\(label) 后隐私未变 (\(stage))")
        }

        let gate = PlaylistWriteGate(minIntervalMs: 2_100)
        let writeGw = NetworkPlaylistGateway(client: client, credential: credCookieForWrite(), writeGate: gate)

        // 1. add 已存在曲目（期望服务端 502 重复或 200，二者都不改变歌单内容）
        let addRes = await writeGw.write(command: PlaylistCommand(action: .add, playlistId: target.id, songIds: [existingTrackId]))
        print("NETZERO_PROBE add_existing code=\(addRes.businessCode.map(String.init) ?? "nil") kind=\(addRes.kind.rawValue) msg=\(addRes.message)")
        try await assertUnchanged("add 已存在曲目", "add")

        // 2. 同名 update/name
        let nameDraft = PlaylistDraft(name: beforeName, description: beforeDesc, privacy: beforePrivacy)
        let nameRes = await writeGw.write(command: PlaylistCommand(action: .name, playlistId: target.id, draft: nameDraft))
        print("NETZERO_PROBE update_name_same code=\(nameRes.businessCode.map(String.init) ?? "nil") kind=\(nameRes.kind.rawValue) msg=\(nameRes.message)")
        try await assertUnchanged("同名提交", "name")

        // 3. 同简介 desc/update
        let descRes = await writeGw.write(command: PlaylistCommand(action: .description, playlistId: target.id, draft: nameDraft))
        print("NETZERO_PROBE desc_same code=\(descRes.businessCode.map(String.init) ?? "nil") kind=\(descRes.kind.rawValue) msg=\(descRes.message)")
        try await assertUnchanged("同简介提交", "desc")

        // 4. 同隐私 update/privacy
        let privRes = await writeGw.write(command: PlaylistCommand(action: .privacy, playlistId: target.id, draft: nameDraft))
        print("NETZERO_PROBE privacy_same code=\(privRes.businessCode.map(String.init) ?? "nil") kind=\(privRes.kind.rawValue) msg=\(privRes.message)")
        try await assertUnchanged("同隐私提交", "privacy")

        print("NETZERO_PROBE_ALL_UNCHANGED playlist_kind=owned_normal tracks=\(before.trackIds.count) uid_checked=\(uid > 0)")
    }

    private func credCookieForWrite() -> String {
        (try? loadDevCredential().cookie) ?? ""
    }
}
