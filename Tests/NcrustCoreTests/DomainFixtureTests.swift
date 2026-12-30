import XCTest
import CoreFoundation
@testable import NcrustCore

final class DomainFixtureTests: XCTestCase {
    private func fixturesRootURL() throws -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["NCRUST_SPEC_FIXTURES_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
        }
        var dir = URL(fileURLWithPath: #filePath, isDirectory: false).deletingLastPathComponent()
        for _ in 0..<10 {
            var isDir: ObjCBool = false
            let marker = dir.appendingPathComponent("spec/fixtures/crypto", isDirectory: true)
            if fm.fileExists(atPath: marker.path, isDirectory: &isDir), isDir.boolValue {
                return dir.appendingPathComponent("spec/fixtures", isDirectory: true)
            }
            dir = dir.deletingLastPathComponent()
        }
        throw NSError(
            domain: "DomainFixtureTests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "未找到共享测试夹具 spec/fixtures：请先运行 ./scripts/sync_spec.sh 从原仓库 GuitaristRin/Ncrust 拉取（或设置 NCRUST_SPEC_FIXTURES_DIR 指向 spec/fixtures 目录）"]
        )
    }

    private func loadCases(_ relativePath: String) throws -> [[String: Any]] {
        let root = try fixturesRootURL()
        let url = root.appendingPathComponent(relativePath)
        let data = try Data(contentsOf: url)
        let obj = try JSONSerialization.jsonObject(with: data)
        guard let raw = obj as? [Any] else {
            XCTFail("夹具不是数组: \(relativePath)")
            return []
        }
        let dicts = raw.compactMap { $0 as? [String: Any] }
        XCTAssertEqual(dicts.count, raw.count, "夹具数组元素应全部为对象: \(relativePath)")
        XCTAssertFalse(dicts.isEmpty, "夹具不应为空: \(relativePath)")
        return dicts
    }

    private func context(_ testCase: [String: Any]) -> String {
        let id = testCase["id"] as? String ?? "<no-id>"
        let desc = testCase["description"] as? String ?? ""
        return "\(id) | \(desc)"
    }

    private func int64Value(_ any: Any?) -> Int64? {
        guard let any, !(any is NSNull) else { return nil }
        if let num = any as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            return num.int64Value
        }
        if let str = any as? String {
            return Int64(str)
        }
        return nil
    }

    private func int64Array(_ any: Any?) -> [Int64] {
        guard let arr = any as? [Any] else { return [] }
        return arr.compactMap { int64Value($0) }
    }

    private func stringArray(_ any: Any?) -> [String] {
        guard let arr = any as? [String] else { return [] }
        return arr
    }

    func testQualityLadderFixtures() throws {
        XCTAssertEqual(
            QualityLadder.levels,
            ["standard", "higher", "exhigh", "lossless", "hires", "jyeffect", "dolby"]
        )
        XCTAssertEqual(QualityLadder.indexOf("hires"), 4)
        XCTAssertEqual(QualityLadder.indexOf("sky"), -1)
        XCTAssertEqual(QualityLadder.indexOf(nil), -1)

        let cases = try loadCases("quality/quality.json")
        var matched = 0
        for testCase in cases {
            let ctx = context(testCase)
            let kind = testCase["kind"] as? String ?? ""
            let input = testCase["input"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            switch kind {
            case "ladder":
                matched += 1
                let level = input["level"] as? String ?? ""
                let supportsFlac = input["supportsFlac"] as? Bool ?? false
                XCTAssertEqual(
                    QualityLadder.ladder(level: level, supportsFlac: supportsFlac),
                    stringArray(expect["levels"]),
                    ctx
                )
            case "retry":
                matched += 1
                let level = input["level"] as? String ?? ""
                let expectedNext = expect["nextLevel"] as? String
                XCTAssertEqual(QualityLadder.retryNext(currentLevel: level), expectedNext, ctx)
            case "preference":
                matched += 1
                let index = int64Value(input["index"]).map(Int.init) ?? Int.min
                XCTAssertEqual(
                    QualityLadder.preferenceLevel(index: index),
                    expect["level"] as? String,
                    ctx
                )
            default:
                XCTFail("未知 quality kind=\(kind): \(ctx)")
            }
        }
        XCTAssertEqual(matched, cases.count)
        XCTAssertEqual(cases.count, 23)
    }

    func testPlaybackEntitlementFixtures() throws {
        let cases = try loadCases("entitlement/playback.json")
        var matched = 0
        for testCase in cases {
            let ctx = context(testCase)
            let kind = testCase["kind"] as? String ?? ""
            guard kind == "playback" else {
                XCTFail("未知 entitlement kind=\(kind): \(ctx)")
                continue
            }
            matched += 1
            let input = testCase["input"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            let requestedLevel = input["requestedLevel"] as? String ?? ""
            let sessionValid = input["sessionValid"] as? Bool ?? false
            let item = (input["item"] as? [String: Any]).map { PlaybackItem(dictionary: $0) }
            let privilege: SongPrivilege? = (input["privilege"] as? [String: Any]).map { p in
                SongPrivilege(
                    st: p["st"].flatMap { int64Value($0) }.map(Int.init),
                    pl: int64Value(p["pl"]),
                    fee: p["fee"].flatMap { int64Value($0) }.map(Int.init)
                )
            }

            let result = classifyPlayback(
                requestedLevel: requestedLevel,
                sessionValid: sessionValid,
                item: item,
                privilege: privilege
            )
            let expectKind = expect["kind"] as? String ?? ""
            switch (expectKind, result) {
            case ("full", .full(let capped, let cappedTo, let cappedReason)):
                XCTAssertEqual(capped, expect["capped"] as? Bool, ctx)
                if let expectedCappedTo = expect["cappedTo"] as? String {
                    XCTAssertEqual(cappedTo, expectedCappedTo, ctx)
                } else {
                    XCTAssertNil(cappedTo, ctx)
                }
                if let expectedReason = expect["cappedReason"] as? String {
                    XCTAssertEqual(cappedReason?.rawValue, expectedReason, ctx)
                } else {
                    XCTAssertNil(cappedReason, ctx)
                }
            case ("trial", .trial(let seconds, let reason)):
                XCTAssertEqual(seconds, int64Value(expect["trialSeconds"]).map(Int.init), ctx)
                XCTAssertEqual(reason.rawValue, expect["reason"] as? String, ctx)
            case ("unavailable", .unavailable(let reason)):
                XCTAssertEqual(reason.rawValue, expect["reason"] as? String, ctx)
            default:
                XCTFail("expect.kind=\(expectKind) 与结果 \(result) 不匹配: \(ctx)")
            }
        }
        XCTAssertEqual(matched, cases.count)
        XCTAssertEqual(cases.count, 12)
    }

    func testVipFixtures() throws {
        let cases = try loadCases("entitlement/vip.json")
        var matched = 0
        let localNow: Int64 = 1_792_000_000_000
        for testCase in cases {
            let ctx = context(testCase)
            guard (testCase["kind"] as? String) == "vip" else {
                XCTFail("非 vip kind: \(ctx)")
                continue
            }
            matched += 1
            let input = testCase["input"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            let response = input["response"] as? [String: Any]

            let fromDict = deriveVip(response: response, localNow: localNow)
            let typed = response.map { VipInfoResponse(dictionary: $0) }
            let fromTyped = deriveVip(typed, localNow: localNow)
            XCTAssertEqual(fromDict, fromTyped, ctx)

            XCTAssertEqual(fromDict.stateName, expect["state"] as? String, ctx)
            if let expectedKind = expect["kind"] as? String {
                XCTAssertEqual(fromDict.kind?.rawValue, expectedKind, ctx)
            }
            if let expectedExpireAt = int64Value(expect["expireAt"]) {
                XCTAssertEqual(fromDict.expireAt, expectedExpireAt, ctx)
            }
            XCTAssertEqual(deriveVip(dictionary: response, localNow: localNow), fromDict, ctx)
        }
        XCTAssertEqual(matched, cases.count)
        XCTAssertEqual(cases.count, 6)
    }

    func testSessionFixtures() throws {
        let cases = try loadCases("entitlement/session.json")
        var matched = 0
        for testCase in cases {
            let ctx = context(testCase)
            guard (testCase["kind"] as? String) == "session" else {
                XCTFail("非 session kind: \(ctx)")
                continue
            }
            matched += 1
            let input = testCase["input"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            let hasCookie = input["hasCookie"] as? Bool ?? false
            let accountGet = input["accountGet"] as? [String: Any]
            let otherApiCode = int64Value(input["otherApiCode"]).map(Int.init)

            let fromDict = deriveSession(
                hasCookie: hasCookie,
                accountGet: accountGet,
                otherApiCode: otherApiCode
            )
            let typedResponse = accountGet.map { AccountGetResponse(dictionary: $0) }
            let fromTyped = deriveSession(
                hasCookie: hasCookie,
                accountGetResponse: typedResponse,
                otherApiCode: otherApiCode
            )
            XCTAssertEqual(fromDict, fromTyped, ctx)
            XCTAssertEqual(fromDict.stateName, expect["state"] as? String, ctx)
            if case .valid = fromDict {
                XCTAssertTrue(fromDict.isValid, ctx)
                XCTAssertEqual(fromDict.vip, .unknown, ctx)
            }
        }
        XCTAssertEqual(matched, cases.count)
        XCTAssertEqual(cases.count, 6)
    }

    func testQueueFixtures() throws {
        let cases = try loadCases("queue/queue.json")
        var seenOpTypes: Set<String> = []
        for testCase in cases {
            let ctx = context(testCase)
            guard (testCase["kind"] as? String) == "op" else {
                XCTFail("非 op kind: \(ctx)")
                continue
            }
            let input = testCase["input"] as? [String: Any] ?? [:]
            let op = input["op"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            let initialIds = int64Array(input["queue"])
            let initialCurrent = int64Value(input["current"]).map(Int.init) ?? -1
            let modeName = input["mode"] as? String ?? ""
            guard let mode = QueueMode(name: modeName) else {
                XCTFail("未知播放模式 \(modeName): \(ctx)")
                continue
            }
            let opType = op["type"] as? String ?? ""
            seenOpTypes.insert(opType)

            var intQueue = QueueLogic<Int64>(
                queue: initialIds,
                currentIndex: initialCurrent,
                mode: mode,
                idOf: { $0 }
            )
            var songQueue = QueueLogic<Song>(
                queue: initialIds.map { Song(id: $0, name: "s\($0)") },
                currentIndex: initialCurrent,
                mode: mode,
                idKey: \.id
            )

            let returnedInt: Int64?
            switch opType {
            case "next":
                returnedInt = intQueue.next()
                XCTAssertEqual(songQueue.next()?.id, returnedInt, ctx)
            case "previous":
                returnedInt = intQueue.previous()
                XCTAssertEqual(songQueue.previous()?.id, returnedInt, ctx)
            case "insertNext":
                let id = int64Value(op["id"]) ?? 0
                intQueue.insertNext(id)
                songQueue.insertNext(Song(id: id, name: "s\(id)"))
                returnedInt = nil
            case "append":
                let id = int64Value(op["id"]) ?? 0
                intQueue.append(id)
                songQueue.append(Song(id: id, name: "s\(id)"))
                returnedInt = nil
            case "playSong":
                let id = int64Value(op["id"]) ?? 0
                intQueue.playSong(id)
                songQueue.playSong(Song(id: id, name: "s\(id)"))
                returnedInt = nil
            case "insertAllNext":
                let ids = int64Array(op["ids"])
                intQueue.insertAllNext(ids)
                songQueue.insertAllNext(ids.map { Song(id: $0, name: "s\($0)") })
                returnedInt = nil
            case "appendAll":
                let ids = int64Array(op["ids"])
                intQueue.appendAll(ids)
                songQueue.appendAll(ids.map { Song(id: $0, name: "s\($0)") })
                returnedInt = nil
            case "remove":
                let idx = int64Value(op["index"]).map(Int.init) ?? -1
                intQueue.remove(at: idx)
                songQueue.remove(at: idx)
                returnedInt = nil
            case "move":
                let from = int64Value(op["from"]).map(Int.init) ?? -1
                let to = int64Value(op["to"]).map(Int.init) ?? -1
                intQueue.move(from: from, to: to)
                songQueue.move(from: from, to: to)
                returnedInt = nil
            case "playFrom":
                let idx = int64Value(op["index"]).map(Int.init) ?? -1
                intQueue.playFrom(idx)
                songQueue.playFrom(idx)
                returnedInt = nil
            case "replace":
                let ids = int64Array(op["ids"])
                intQueue.replace(ids)
                songQueue.replace(ids.map { Song(id: $0, name: "s\($0)") })
                returnedInt = nil
            default:
                XCTFail("未实现的 queue op.type=\(opType): \(ctx)")
                returnedInt = nil
            }

            let expectedIds = int64Array(expect["queue"])
            let expectedCurrent = int64Value(expect["current"]).map(Int.init) ?? -1
            XCTAssertEqual(intQueue.queue, expectedIds, "\(ctx) [Int64 queue]")
            XCTAssertEqual(intQueue.currentIndex, expectedCurrent, "\(ctx) [Int64 current]")
            XCTAssertEqual(songQueue.queue.map(\.id), expectedIds, "\(ctx) [Song queue]")
            XCTAssertEqual(songQueue.currentIndex, expectedCurrent, "\(ctx) [Song current]")

            if expectedCurrent >= 0, !expectedIds.isEmpty {
                XCTAssertEqual(intQueue.currentSong, expectedIds[expectedCurrent], ctx)
                XCTAssertEqual(songQueue.currentSong?.id, expectedIds[expectedCurrent], ctx)
            }

            if expect["shuffleValid"] as? Bool == true {
                assertShuffleValid(intQueue, ctx: ctx)
                assertShuffleValid(songQueue, ctx: ctx)
            }

            if expect.keys.contains("returned") {
                let expectedReturned = int64Value(expect["returned"])
                XCTAssertEqual(returnedInt, expectedReturned, "\(ctx) returned")
            }
        }
        XCTAssertEqual(cases.count, 37)
        XCTAssertEqual(
            seenOpTypes,
            ["next", "previous", "insertNext", "append", "playSong", "insertAllNext", "appendAll", "remove", "move", "playFrom", "replace"]
        )
    }

    private func assertShuffleValid<T>(_ q: QueueLogic<T>, ctx: String) {
        XCTAssertEqual(q.shuffledIndices.count, q.queue.count, ctx)
        XCTAssertEqual(Set(q.shuffledIndices), Set(q.queue.indices), ctx)
        XCTAssertTrue(q.shuffledIndices.allSatisfy { q.queue.indices.contains($0) }, ctx)
        XCTAssertEqual(q.shuffledIndices.first, q.currentIndex, ctx)
        XCTAssertEqual(q.shuffledPosition, 0, ctx)
    }

    func testLrcFixtures() throws {
        let cases = try loadCases("lrc/lrc.json")
        var matched = 0
        for testCase in cases {
            let ctx = context(testCase)
            let kind = testCase["kind"] as? String ?? ""
            let input = testCase["input"] as? [String: Any] ?? [:]
            let expect = testCase["expect"] as? [String: Any] ?? [:]
            let expectedRaw = expect["lines"] as? [Any] ?? []
            let expectedLines: [LrcLine] = expectedRaw.compactMap { item in
                guard let dict = item as? [String: Any], let timeMs = int64Value(dict["timeMs"]) else { return nil }
                return LrcLine(
                    timeMs: timeMs,
                    text: dict["text"] as? String ?? "",
                    translation: dict["translation"] as? String ?? ""
                )
            }

            switch kind {
            case "parse":
                matched += 1
                let actual = LrcParser.parse(input["lrc"] as? String ?? "")
                XCTAssertEqual(expectedLines.count, expectedRaw.count, ctx)
                XCTAssertEqual(actual, expectedLines, ctx)
            case "merge":
                matched += 1
                let actual = LrcParser.merge(
                    lrc: input["lrc"] as? String ?? "",
                    tlyric: input["tlyric"] as? String ?? ""
                )
                XCTAssertEqual(expectedLines.count, expectedRaw.count, ctx)
                XCTAssertEqual(actual, expectedLines, ctx)
            default:
                XCTFail("未知 lrc kind=\(kind): \(ctx)")
            }
        }
        XCTAssertEqual(matched, cases.count)
        XCTAssertEqual(cases.count, 7)
    }
}
