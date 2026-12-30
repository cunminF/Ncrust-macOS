import Foundation
import NcrustCore
import XCTest
@testable import NcrustOffline

final class OfflineDownloadModelTests: XCTestCase {
    func testFlacAndMp3MagicDetectionWorks() {
        let flac = Data([0x66, 0x4C, 0x61, 0x43, 0, 0])
        XCTAssertEqual(DownloadFormatVerifier.detectAudioExt(flac), "flac")
        let mp3Id3 = Data([UInt8(ascii: "I"), UInt8(ascii: "D"), UInt8(ascii: "3"), 4, 0])
        XCTAssertEqual(DownloadFormatVerifier.detectAudioExt(mp3Id3), "mp3")
        let mp3Sync = Data([0xFF, 0xFB, 0x90])
        XCTAssertEqual(DownloadFormatVerifier.detectAudioExt(mp3Sync), "mp3")
        XCTAssertNil(DownloadFormatVerifier.detectAudioExt(Data([0x00, 0x01, 0x02, 0x03])))
    }

    func testNcmHeaderIsAlwaysRejected() {
        let ncm = Data([0x43, 0x54, 0x45, 0x4E, 0x46, 0x44, 0x41, 0x4D])
        XCTAssertTrue(DownloadFormatVerifier.isNcmHeader(ncm))
        XCTAssertNil(DownloadFormatVerifier.detectAudioExt(ncm))
    }

    func testContainerMappingAndQualityLaddersAreStrict() {
        XCTAssertEqual(DownloadFormatVerifier.expectedExtForType("flac"), "flac")
        XCTAssertEqual(DownloadFormatVerifier.expectedExtForType("mp3"), "mp3")
        XCTAssertNil(DownloadFormatVerifier.expectedExtForType("m4a"))
        XCTAssertNil(DownloadFormatVerifier.expectedExtForType("mp4"))
        XCTAssertEqual(DownloadQualityMode.losslessOnly.ladder, ["lossless"])
        XCTAssertFalse(DownloadQualityMode.mp3First.ladder.contains("lossless"))
        XCTAssertEqual(DownloadQualityMode.losslessFirst.ladder.first, "lossless")

        XCTAssertEqual(DownloadQualityMode.losslessFirst.ladder, ["lossless", "exhigh", "higher", "standard"])
        XCTAssertEqual(DownloadQualityMode.mp3First.ladder, ["exhigh", "higher", "standard"])
        XCTAssertEqual(DownloadQualityMode.fromWire("lossless_only"), .losslessOnly)
        XCTAssertEqual(DownloadQualityMode.fromWire("mp3_first"), .mp3First)
        XCTAssertEqual(DownloadQualityMode.fromWire("unknown"), .losslessFirst)
        XCTAssertEqual(DownloadQualityMode.fromWire(nil), .losslessFirst)
    }

    func testFileNamesAreSanitizedAndCollisionSafe() {
        let clean = DownloadFormatVerifier.baseFileName(artist: "A/B", title: "C:*?", ext: "mp3")
        XCTAssertFalse(clean.contains("/"))
        XCTAssertFalse(clean.contains(":"))
        XCTAssertEqual(clean, "A B - C.mp3")
        let used: Set<String> = ["artist - title.mp3"]
        let resolved = DownloadFormatVerifier.resolveNonConflictingName(
            candidate: "Artist - Title.mp3",
            ext: "mp3",
            songId: 12345,
            usedNamesLower: used
        )
        XCTAssertEqual(resolved, "Artist - Title_12345.mp3")
        XCTAssertEqual(
            DownloadFormatVerifier.resolveNonConflictingName(
                candidate: "Other.mp3",
                ext: "mp3",
                songId: 1,
                usedNamesLower: used
            ),
            "Other.mp3"
        )
        XCTAssertEqual(DownloadFormatVerifier.baseFileName(artist: "", title: "纯标题", ext: "flac"), "纯标题.flac")
        XCTAssertEqual(DownloadFormatVerifier.sanitizeComponent("a\\b<c>d|e.f. "), "a b c d e.f")
    }

    func testTreeLabelsAreReadable() {
        XCTAssertEqual(
            DownloadFormatVerifier.formatTreeDocumentId("primary:Download/Music", internalLabel: "内部存储", sdLabel: "存储卡"),
            "内部存储/Download/Music"
        )
        XCTAssertEqual(
            DownloadFormatVerifier.formatTreeDocumentId("ABCD-1234:Music", internalLabel: "内部存储", sdLabel: "存储卡"),
            "存储卡(ABCD-1234)/Music"
        )
    }

    func testDownloadedEntryJsonRoundTripsAndBuildsSongItem() throws {
        let snap = DownloadSongSnapshot(
            id: 42,
            name: "Title",
            artist: "Artist1/Artist2",
            albumName: "Album",
            coverUrl: "https://img/cover.jpg",
            durationMs: 200000,
            privilegeFee: 1,
            privilegeSt: 0
        )
        let entry = DownloadedEntry(
            song: snap,
            uri: "content://media/1",
            fileName: "Artist - Title.flac",
            ext: "flac",
            level: "lossless",
            br: 1_000_000,
            sizeBytes: 50_000_000,
            tree: nil,
            localCoverUri: "file:///local/cover.jpg",
            downloadedAt: 123_456_789
        )
        let encoded = try JSONEncoder().encode(entry)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(
            Set(obj.keys),
            Set(["song", "uri", "fileName", "ext", "level", "br", "size", "tree", "coverLocal", "at"])
        )
        let songObj = try XCTUnwrap(obj["song"] as? [String: Any])
        XCTAssertEqual(Set(songObj.keys), Set(["id", "name", "artist", "album", "cover", "dur", "fee", "st"]))
        XCTAssertTrue(obj["tree"] is NSNull)

        let back = try JSONDecoder().decode(DownloadedEntry.self, from: encoded)
        XCTAssertEqual(back.song.id, 42)
        XCTAssertEqual(back.ext, "flac")
        XCTAssertEqual(back.sizeBytes, 50_000_000)
        XCTAssertNil(back.tree)
        let si = back.toSong()
        XCTAssertEqual(si.album?.picUrl, "file:///local/cover.jpg")
        XCTAssertEqual(si.name, "Title")
        XCTAssertEqual(si.id, 42)
        XCTAssertEqual(si.artists?.first?.name, "Artist1/Artist2")

        let snapKeysObj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snap)) as? [String: Any])
        XCTAssertEqual(Set(snapKeysObj.keys), Set(["id", "name", "artist", "album", "cover", "dur", "fee", "st"]))
    }
}
