import XCTest
import Foundation
import NcrustCore
import NcrustNetwork
@testable import NcrustApp

final class PlaylistAppIntegrationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUp() {
        super.setUp()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ncrust-pl-app-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempRoot)
        super.tearDown()
    }

    func testPlaylistManagementSettingDefaultsFalseAndPersists() throws {
        XCTAssertFalse(AppSettings().playlistManagementEnabled)
        let legacyJSON = Data("{\"qualityIndex\":3,\"volume\":0.8}".utf8)
        let decodedLegacy = try JSONDecoder().decode(AppSettings.self, from: legacyJSON)
        XCTAssertFalse(decodedLegacy.playlistManagementEnabled, "missing key defaults to false")

        var s = AppSettings()
        s.playlistManagementEnabled = true
        let re = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        XCTAssertTrue(re.playlistManagementEnabled)
    }

    @MainActor
    func testConfirmPromptBuildersDoNotTouchLocalPlaybackQueue() {
        let client = NcmAPIClient(storageDirectory: tempRoot.appendingPathComponent("store"))
        let persistence = AppPersistence(directory: tempRoot.appendingPathComponent("persist"))
        let app = AppModel(client: client, persistence: persistence)
        let songs = [
            Song(id: 101, name: "A"),
            Song(id: 102, name: "B"),
            Song(id: 103, name: "C")
        ]
        app.player.replaceQueue(uniqueSongs: songs, startIndex: 1, nextMode: .cycle, nextFmMode: false, sourceId: "", sourceTitle: "初始队列")
        app.settings.playlistManagementEnabled = true
        let before = app.player.queue.map(\.id)

        app.requestDeletePlaylistConfirm(playlistId: 42, name: "测试歌单")
        XCTAssertNotNil(app.playlistConfirm)
        XCTAssertTrue(app.playlistConfirm?.isDestructive ?? false)
        XCTAssertTrue(app.playlistConfirm?.message.contains("备份") ?? false)
        app.playlistConfirm = nil

        app.requestRemoveSongsConfirm(playlistId: 42, playlistName: "测试歌单", songIds: [101, 101, 102])
        XCTAssertEqual(app.playlistConfirm?.confirmTitle, "确认移除")
        app.playlistConfirm = nil

        app.requestSaveReorderConfirm(playlistId: 42, playlistName: "测试歌单", orderedIds: [102, 101, 103])
        XCTAssertTrue(app.playlistConfirm?.message.contains("op=update") ?? false)
        XCTAssertTrue(app.playlistConfirm?.message.contains("完全同集") ?? false)
        app.playlistConfirm = nil

        app.playlistManager.close()
        XCTAssertEqual(app.player.queue.map(\.id), before, "playlist management prompt lifecycle never touches local playback queue")
        XCTAssertEqual(app.player.currentSong?.id, 102)
        XCTAssertFalse(app.player.fmMode)
    }

}
