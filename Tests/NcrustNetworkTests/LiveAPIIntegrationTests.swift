import XCTest
import Foundation
@testable import NcrustNetwork
import NcrustCore

final class LiveAPIIntegrationTests: XCTestCase {
    private func skipUnlessEnabled() throws {
        guard ProcessInfo.processInfo.environment["NCRUST_LIVE_TEST"] == "1" else {
            throw XCTSkip("真实网络集成测试默认跳过（设 NCRUST_LIVE_TEST=1 运行）")
        }
    }

    private func makeTempDir() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ncrust-live-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testLiveAccountSearchLyricURLAndPlaylistWithSyncedCookie() async throws {
        try skipUnlessEnabled()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let cookieFile = home.appendingPathComponent(".ncrust-macos-dev/cookie.txt")
        let deviceFile = home.appendingPathComponent(".ncrust-macos-dev/device_id.txt")
        guard let cookie = try? String(contentsOf: cookieFile, encoding: .utf8), !cookie.isEmpty else {
            throw XCTSkip("未找到安卓同步的测试 Cookie 文件")
        }
        let deviceId = try? String(contentsOf: deviceFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)

        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let client = NcmAPIClient(
            storageDirectory: tempDir.appendingPathComponent("store"),
            initialDeviceId: (deviceId?.count == 32) ? deviceId : nil
        )
        await client.updateCookieForExplicitLogin(cookie)
        let epochAtStart = client.sessionEpoch()

        // 1. 会话有效性（account/get + deriveSession）
        let accountRaw = try await client.getAccountRaw()
        let session = deriveSession(hasCookie: true, accountGet: accountRaw)
        XCTAssertTrue(session.isValid, "同步来的真实 Cookie 应通过 account/get 判定为 Valid，实际：\(session.stateName)")
        let userId = try XCTUnwrap(session.userId)
        print("LIVE_OK session=valid userId=\(userId) nickname=\(session.nickname ?? "")")

        // 2. VIP 状态（只读 weapi）
        if let vipRaw = try? await client.getVipInfoRaw(userId: userId) {
            let vip = deriveVip(vipRaw)
            print("LIVE_OK vip state=\(vip.stateName) kind=\(vip.kind?.rawValue ?? "nil")")
        }

        // 3. 搜索
        let search = try await client.search(keyword: "林俊杰 江南", type: 1, limit: 8)
        XCTAssertFalse(search.songs.isEmpty, "真实搜索应返回歌曲")
        print("LIVE_OK search first=\(search.songs.first?.name ?? "") id=\(search.songs.first?.id ?? 0) count=\(search.songs.count)")

        // 4. 取链与音频头校验（用真实 URL 拉前 64 字节验证文件魔数）
        var foundPlayableURL: String? = nil
        var foundSong: Song? = nil
        for song in search.songs.prefix(6) {
            let urlRes = await client.fetchSongURL(songId: song.id, level: "lossless", privilege: song.privilege)
            if let url = urlRes.remoteURL {
                let (data, _) = try await URLSession.shared.bytes(from: url)
                var prefix = Data()
                var count = 0
                for try await byte in data {
                    prefix.append(byte)
                    count += 1
                    if count >= 64 { break }
                }
                let isFlac = prefix.count >= 4 && prefix[0] == 0x66 && prefix[1] == 0x4C && prefix[2] == 0x61 && prefix[3] == 0x43
                let isMp3 = prefix.count >= 3 && (prefix[0] == 0x49 || (prefix[0] == 0xFF))
                print("LIVE_OK song=\(song.id) level=\(urlRes.actualLevel ?? "?") trial=\(urlRes.isTrial) bytesPrefix=\(prefix.count) flac=\(isFlac) mp3=\(isMp3)")
                if isFlac || isMp3, !urlRes.isTrial {
                    foundPlayableURL = url.absoluteString
                    foundSong = song
                    break
                }
            }
        }
        let playable = try XCTUnwrap(foundPlayableURL, "至少一首搜索到的歌曲应能拿到完整可播放 FLAC/MP3 流")
        XCTAssertFalse(playable.isEmpty)
        XCTAssertNotNil(foundSong)

        // 5. 歌词
        if let song = foundSong {
            let lyric = try await client.getLyric(songId: song.id)
            let lines = LrcParser.parse(lyric.lrc)
            XCTAssertFalse(lines.isEmpty, "歌词解析应产生非空行")
            print("LIVE_OK lyric lines=\(lines.count) mergedWithTrans=\(LrcParser.merge(lrc: lyric.lrc, tlyric: lyric.tlyric).count)")
        }

        // 6. 用户歌单与红心读取（只读）
        let (playlists, complete) = try await client.getUserPlaylistsComplete(uid: userId, pageLimit: 100)
        XCTAssertFalse(playlists.isEmpty)
        let likedPid = await client.getLikedPlaylistId(uid: userId)
        XCTAssertNotNil(likedPid, "应能定位『我喜欢的音乐』红心歌单")
        let likedIds = await client.getLikedTrackIds(uid: userId)
        if case .success(let ids) = likedIds {
            print("LIVE_OK playlists=\(playlists.count) complete=\(complete) likedTrackIds=\(ids.count)")
        } else {
            XCTFail("红心歌单 trackIds 读取失败")
        }

        if let nonSpecial = playlists.first(where: { $0.specialType == 0 && $0.trackCount > 0 && $0.trackCount < 800 }) {
            let detail = try await client.getPlaylistDetail(playlistId: nonSpecial.id)
            print("LIVE_OK playlistDetail id=\(nonSpecial.id) trackCount=\(detail.trackCount) fetchedSongs=\(detail.songs.count) idSnapshotComplete=\(detail.isCompleteIDSnapshot)")
            XCTAssertFalse(detail.songs.isEmpty)
            XCTAssertTrue(detail.isCompleteIDSnapshot, "trackIds 应满足完整性判定")
        }

        // 6.5 登录态个性化首页接口
        let recPlaylists = try await client.getRecommendPlaylists()
        let dailySongs = try await client.getDailyRecommendSongs()
        print("LIVE_OK loggedIn recPlaylists=\(recPlaylists.count) dailySongs=\(dailySongs.count)")
        XCTAssertFalse(recPlaylists.isEmpty, "登录态推荐歌单（含私人雷达）应非空")
        XCTAssertFalse(dailySongs.isEmpty, "登录态每日推荐应非空")

        // 7. 确认会话在整轮请求后仍然有效（Set-Cookie 轮换不会误增 epoch 或清 cookie）
        print("LIVE_OK loginEpoch start=\(epochAtStart) end=\(client.sessionEpoch()) cookieStillPresent=\(client.currentCookie()?.contains("MUSIC_U=") ?? false)")
        XCTAssertTrue(client.cookieSession.hasLoginCredential)
    }

    func testLiveAnonymousQRUnikeyAndPollFlow() async throws {
        try skipUnlessEnabled()
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let client = NcmAPIClient(storageDirectory: tempDir)

        let qr = try await client.getLoginQRKey()
        XCTAssertFalse(qr.unikey.isEmpty)
        XCTAssertEqual(qr.qrContent, "https://music.163.com/login?codekey=\(qr.unikey)")
        print("LIVE_OK QR unikey obtained, length=\(qr.unikey.count), qrimg present=\(qr.qrimg != nil)")

        let status = try await client.checkLoginQR(key: qr.unikey)
        print("LIVE_OK QR poll code=\(status.code)")
        XCTAssertTrue([800, 801, 802].contains(status.code), "未扫码状态应为 800/801/802，实际 \(status.code)")
    }

    func testLiveHomeDiscoveryAndArtist() async throws {
        try skipUnlessEnabled()
        let tempDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let client = NcmAPIClient(storageDirectory: tempDir)

        async let newSongsReq = client.getNewSongs(limit: 20)
        async let newAlbumsReq = client.getNewAlbums(limit: 8)

        let ns = try await newSongsReq
        let na = try await newAlbumsReq
        print("LIVE_OK anonymous discovery: newSongs=\(ns.count) newAlbums=\(na.count)")
        XCTAssertFalse(ns.isEmpty)
        XCTAssertFalse(na.isEmpty)
        XCTAssertGreaterThan(ns[0].id, 0)

        let albumDetail = try await client.getAlbumDetail(id: na[0].id)
        XCTAssertFalse(albumDetail.songs.isEmpty)
        print("LIVE_OK albumDetail=\(albumDetail.name) tracks=\(albumDetail.songs.count)")

        let artistSearch = try await client.search(keyword: "林俊杰", type: 100, limit: 5)
        let artistId = try XCTUnwrap(artistSearch.artists.first?.id)
        let artistDetail = try await client.getArtistDetail(id: artistId)
        XCTAssertFalse(artistDetail.hotSongs.isEmpty)
        print("LIVE_OK artistDetail=\(artistDetail.artist.name) hotSongs=\(artistDetail.hotSongs.count) albums=\(artistDetail.albums.count)")

        let simi = await client.getSimilarSongs(songId: 108914, limit: 10)
        print("LIVE_OK similarSongs=\(simi.count)")
        XCTAssertFalse(simi.isEmpty)
    }
}
