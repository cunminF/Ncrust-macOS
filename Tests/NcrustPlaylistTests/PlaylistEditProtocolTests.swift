import XCTest
import NcrustCore
@testable import NcrustPlaylist

final class PlaylistEditProtocolTests: XCTestCase {
    func testAddSongsPayloadWhitelistsOpAdd() {
        let p = PlaylistProtocol.addSongsPayload(playlistId: 42, songIds: [1, 2, 3])
        XCTAssertEqual(p["op"], "add")
        XCTAssertEqual(p["pid"], "42")
        XCTAssertEqual(p["trackIds"], "[1,2,3]")
        XCTAssertEqual(p["imme"], "true")
        XCTAssertEqual(Set(p.keys), ["op", "pid", "trackIds", "imme"])
    }

    func testRemoveSongsPayloadWhitelistsOpDel() {
        let p = PlaylistProtocol.removeSongsPayload(playlistId: 42, songIds: [1])
        XCTAssertEqual(p["op"], "del")
        XCTAssertEqual(p["pid"], "42")
        XCTAssertEqual(p["trackIds"], "[1]")
        XCTAssertEqual(p["imme"], "true")
        XCTAssertEqual(Set(p.keys), ["op", "pid", "trackIds", "imme"])
    }

    func testReorderPayloadMirrorsOfficialUpdateVariant() {
        let p = PlaylistProtocol.reorderSongsPayload(playlistId: 42, orderedIds: [3, 1, 2])
        XCTAssertEqual(p["op"], "update")
        XCTAssertEqual(p["pid"], "42")
        XCTAssertEqual(p["trackIds"], "[3,1,2]")
        XCTAssertEqual(p["imme"], "false")
        XCTAssertEqual(p["ex"], "false")
        XCTAssertEqual(Set(p.keys), ["op", "pid", "trackIds", "imme", "ex"])
    }

    func testPrivacyPayloadCarriesIDAndPrivacy() {
        let p = PlaylistProtocol.privacyPayload(playlistId: 7, privacy: PlaylistProtocol.privacyPrivate)
        XCTAssertEqual(p["id"], "7")
        XCTAssertEqual(p["privacy"], "10")
    }

    private func body(_ code: Int, message: String = "") -> Data {
        let obj: [String: Any] = ["code": code, "message": message]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    func testBusinessCodeMapping() {
        XCTAssertEqual(PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(200)).kind, .success)
        XCTAssertEqual(PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(502)).kind, .duplicate)
        XCTAssertEqual(PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(405)).kind, .rateLimited)
        XCTAssertEqual(PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(403)).kind, .illegalRequest)
        let login = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(301, message: "需要登录"))
        XCTAssertEqual(login.kind, .failure)
        XCTAssertEqual(login.businessCode, 301)
        let b514 = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(514))
        XCTAssertEqual(b514.kind, .failure)
        XCTAssertEqual(b514.businessCode, 514)
        let b518 = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: body(518))
        XCTAssertEqual(b518.kind, .failure)
        XCTAssertEqual(b518.businessCode, 518)
    }

    func testHTTPFailureWithSuccessLookingBodyCannotPass() {
        let res = PlaylistProtocol.parseWriteResponse(httpCode: 503, data: body(200))
        XCTAssertEqual(res.kind, .failure)
        XCTAssertEqual(res.businessCode, -503)
        XCTAssertEqual(res.httpCode, 503)
    }

    func testEmptyNonJSONAndNonDictBodiesFail() {
        for data in [Data(), Data("   \n ".utf8), Data("<html>403</html>".utf8), Data("[]".utf8)] {
            let res = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: data)
            XCTAssertEqual(res.kind, .failure)
            XCTAssertEqual(res.businessCode, -1)
        }
    }

    func testMsgFieldAcceptedWhenMessageAbsentAndPreferredOrder() {
        let onlyMsg = Data("{\"code\":400,\"msg\":\"参数错误\"}".utf8)
        let r1 = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: onlyMsg)
        XCTAssertEqual(r1.kind, .failure)
        XCTAssertEqual(r1.message, "参数错误")

        let both = Data("{\"code\":400,\"message\":\"主文案\",\"msg\":\"次文案\"}".utf8)
        XCTAssertEqual(PlaylistProtocol.parseWriteResponse(httpCode: 200, data: both).message, "主文案")
    }

    func testCreateIDExtractionFromTopLevelOrNestedPlaylist() {
        let top = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: Data("{\"code\":200,\"id\":987}".utf8))
        XCTAssertEqual(top.createdPlaylistId, 987)
        let nested = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: Data("{\"code\":200,\"playlist\":{\"id\":654}}".utf8))
        XCTAssertEqual(nested.createdPlaylistId, 654)
        let none = PlaylistProtocol.parseWriteResponse(httpCode: 200, data: Data("{\"code\":200}".utf8))
        XCTAssertNil(none.createdPlaylistId)
    }

    func testRequestForRejectsInvalidCommands() {
        let invalidDrafts = [
            PlaylistDraft(name: "", description: "", privacy: 10),
            PlaylistDraft(name: "   ", description: "", privacy: 10),
            PlaylistDraft(name: String(repeating: "a", count: 41), description: "", privacy: 10),
            PlaylistDraft(name: "ok", description: String(repeating: "b", count: 1001), privacy: 10),
            PlaylistDraft(name: "ok", description: "", privacy: 3)
        ]
        for draft in invalidDrafts {
            for action in [PlaylistAction.create, .name, .description, .privacy] {
                let cmd = PlaylistCommand(action: action, playlistId: 42, draft: draft, songIds: [])
                XCTAssertNil(PlaylistProtocol.requestFor(command: cmd), "should reject \(action) for invalid draft")
            }
        }
        XCTAssertNil(PlaylistProtocol.requestFor(command: PlaylistCommand(action: .create, draft: nil)))

        let invalidIDs: [PlaylistCommand] = [
            PlaylistCommand(action: .delete, playlistId: 0),
            PlaylistCommand(action: .name, playlistId: -3, draft: PlaylistDraft(name: "ok", privacy: 10)),
            PlaylistCommand(action: .subscribe, playlistId: 0),
            PlaylistCommand(action: .add, playlistId: 42, songIds: []),
            PlaylistCommand(action: .remove, playlistId: 42, songIds: []),
            PlaylistCommand(action: .add, playlistId: 42, songIds: (1...501).map { Int64($0) }),
            PlaylistCommand(action: .remove, playlistId: 42, songIds: [1, 0]),
            PlaylistCommand(action: .add, playlistId: 42, songIds: [-5]),
            PlaylistCommand(action: .reorder, playlistId: 42, songIds: []),
            PlaylistCommand(action: .reorder, playlistId: 42, songIds: [1, 1, 2]),
            PlaylistCommand(action: .reorder, playlistId: 42, songIds: [0, 2])
        ]
        for cmd in invalidIDs {
            XCTAssertNil(PlaylistProtocol.requestFor(command: cmd), "should reject \(cmd)")
        }

        let okBatch501 = PlaylistCommand(action: .add, playlistId: 42, songIds: (1...500).map { Int64($0) })
        XCTAssertNotNil(PlaylistProtocol.requestFor(command: okBatch501))
        XCTAssertNil(PlaylistProtocol.requestFor(command: PlaylistCommand(action: .add, playlistId: 42, songIds: (1...501).map { Int64($0) })))
    }

    func testAllActionPathsAndOpsAreStrictlyWhitelisted() {
        let draft = PlaylistDraft(name: "  新歌单  ", description: "简介", privacy: 10)
        let cases: [(PlaylistAction, String)] = [
            (.create, "/eapi/playlist/create"),
            (.add, "/eapi/playlist/manipulate/tracks"),
            (.remove, "/eapi/playlist/manipulate/tracks"),
            (.reorder, "/eapi/playlist/manipulate/tracks"),
            (.name, "/eapi/playlist/update/name"),
            (.description, "/eapi/playlist/desc/update"),
            (.privacy, "/eapi/playlist/update/privacy"),
            (.delete, "/eapi/playlist/delete"),
            (.subscribe, "/eapi/playlist/subscribe"),
            (.unsubscribe, "/eapi/playlist/unsubscribe")
        ]
        for (action, expectedPath) in cases {
            let cmd = PlaylistCommand(action: action, playlistId: 42, draft: draft, songIds: [3, 1, 2])
            guard let req = PlaylistProtocol.requestFor(command: cmd) else {
                XCTFail("expected valid request for \(action)")
                continue
            }
            XCTAssertEqual(req.path, expectedPath)
            if let op = req.payload["op"] {
                XCTAssertTrue(["add", "del", "update"].contains(op), "op must be whitelisted literal, got \(op)")
            }
            XCTAssertNil(req.payload["userId"], "must never send userId field")
        }
        let createReq = PlaylistProtocol.requestFor(command: PlaylistCommand(action: .create, draft: draft))!
        XCTAssertEqual(createReq.payload["name"], "新歌单")
        XCTAssertEqual(createReq.payload["privacy"], "10")
        XCTAssertEqual(createReq.payload["type"], "NORMAL")
        XCTAssertEqual(createReq.payload["subType"], "NORMAL")
        XCTAssertNil(createReq.payload["trackIds"])
        let del = PlaylistProtocol.requestFor(command: PlaylistCommand(action: .delete, playlistId: 42))!
        XCTAssertEqual(del.payload["pid"], "42")
        XCTAssertNil(del.payload["ids"])
    }

    func testDraftValidationMatchesUTF16LengthLikeJVM() {
        let emoji20 = String(repeating: "🎵", count: 20)
        let emoji21 = String(repeating: "🎵", count: 21)
        XCTAssertEqual(emoji20.utf16.count, 40)
        XCTAssertTrue(PlaylistDraft(name: emoji20, privacy: 10).valid)
        XCTAssertFalse(PlaylistDraft(name: emoji21, privacy: 10).valid)
        XCTAssertTrue(PlaylistDraft(name: "ok", description: String(repeating: "简", count: 1000), privacy: 0).valid)
        XCTAssertFalse(PlaylistDraft(name: "a", description: String(repeating: "简", count: 1001), privacy: 0).valid)
        XCTAssertEqual(PlaylistDraft.defaultNew.privacy, 10)
    }

    func testPlaylistOwnershipRequiresNotSubscribedMatchingCreatorAndNormalType() {
        let mine = PlaylistSummary(id: 1, name: "n", trackCount: 0, creatorUserId: 9, specialType: 0, privacy: 0)
        XCTAssertTrue(mine.isOwnedBy(userId: 9))
        var collected = mine; collected.subscribed = true
        XCTAssertFalse(collected.isOwnedBy(userId: 9))
        var theirs = mine; theirs.creatorUserId = 5
        XCTAssertFalse(theirs.isOwnedBy(userId: 9))
        var unknownAuthor = mine; unknownAuthor.creatorUserId = 0
        XCTAssertFalse(unknownAuthor.isOwnedBy(userId: 9))
        var special = mine; special.specialType = 5
        XCTAssertFalse(special.isOwnedBy(userId: 9))
        XCTAssertFalse(mine.isOwnedBy(userId: 0))
    }

    private func parseSnapshotJSON(_ json: String) -> PlaylistSnapshot {
        let obj = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        return PlaylistProtocol.parseSnapshot(obj)
    }

    func testSnapshotCompletenessRules() {
        XCTAssertTrue(parseSnapshotJSON("{\"id\":42,\"trackCount\":0,\"trackIds\":[]}").idsComplete)
        XCTAssertTrue(parseSnapshotJSON("{\"id\":42,\"trackCount\":1,\"trackIds\":[{\"id\":1}]}").idsComplete)
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackCount\":2,\"trackIds\":[{\"id\":1},{\"id\":1}]}").idsComplete)
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackCount\":2,\"trackIds\":[{\"id\":1}]}").idsComplete)
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackCount\":0}").idsComplete, "missing trackIds array is never complete")
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackIds\":[]}").idsComplete, "missing trackCount is never complete")
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackCount\":1,\"trackIds\":[{\"id\":0}]}").idsComplete)
        XCTAssertFalse(parseSnapshotJSON("{\"id\":42,\"trackCount\":1,\"trackIds\":[{\"id\":-1}]}").idsComplete)
        let rawInts = parseSnapshotJSON("{\"id\":42,\"trackCount\":2,\"trackIds\":[9,8]}")
        XCTAssertTrue(rawInts.idsComplete)
        XCTAssertEqual(rawInts.trackIds, [9, 8])

        let info = PlaylistProtocol.parseInfo(["id": 42, "name": "x"])
        XCTAssertEqual(info.trackCount, -1)
        XCTAssertEqual(info.specialType, -1)
        XCTAssertEqual(info.privacy, -1)
    }
}
