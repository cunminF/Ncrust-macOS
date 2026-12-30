import XCTest
import CoreFoundation
@testable import NcrustCore

final class ProtocolHelperTests: XCTestCase {
    private let nowMs: Int64 = 1_700_000_000_000
    private let musicHost = "music.163.com"
    private let interfaceHost = "interface.music.163.com"
    private let deviceId = "0123456789abcdef0123456789abcdef"

    private func merge(
        _ current: String?,
        _ host: String?,
        _ headers: [String],
        now: Int64? = nil
    ) -> String? {
        CookieJar.merge(
            currentCookie: current,
            host: host,
            setCookieHeaders: headers,
            nowMs: now ?? nowMs
        )
    }

    func testCookieJarHostAllowlist() {
        for host in [
            "music.163.com",
            "interface.music.163.com",
            "interface3.music.163.com",
            "interfacepc.music.163.com",
            "clientlog.music.163.com",
            "MUSIC.163.COM",
            "music.163.com.",
            " .interface.music.163.com. "
        ] {
            XCTAssertTrue(CookieJar.isAllowedHost(host), "应允许 host=\(String(describing: host))")
        }
        for host in [
            "ac.dun.163yun.com",
            "music.163.com.evil.example",
            "evilmusic.163.com",
            "163.com",
            "com",
            "   ",
            ""
        ] {
            XCTAssertFalse(CookieJar.isAllowedHost(host), "应拒绝 host=\(String(describing: host))")
        }
        XCTAssertFalse(CookieJar.isAllowedHost(nil))
    }

    func testCookieJarMergeOrderOverwriteAndIdempotence() {
        XCTAssertEqual(
            merge(
                "MUSIC_U=old-session; __csrf=csrf-1; deviceId=device-1",
                interfaceHost,
                [
                    "MUSIC_U=new-session; Path=/; Domain=.music.163.com; HttpOnly",
                    "NMTID=nm-1; Max-Age=3600; Path=/"
                ]
            ),
            "MUSIC_U=new-session; __csrf=csrf-1; deviceId=device-1; NMTID=nm-1"
        )
        XCTAssertEqual(
            merge("MUSIC_U=old; __csrf=c", musicHost, ["MUSIC_U=middle", "MUSIC_U=latest"]),
            "MUSIC_U=latest; __csrf=c"
        )
        XCTAssertEqual(
            merge("MUSIC_U=old", musicHost, ["MUSIC_U=abc=def; Path=/"]),
            "MUSIC_U=abc=def"
        )
        XCTAssertEqual(
            merge(nil, musicHost, ["MUSIC_U=u", "__csrf=c"]),
            "MUSIC_U=u; __csrf=c"
        )
        XCTAssertNil(merge("MUSIC_U=u", musicHost, ["__csrf=; Max-Age=0"]))
        XCTAssertNil(merge("MUSIC_U=u; __csrf=c", musicHost, ["MUSIC_U=u; Path=/; Domain=.music.163.com"]))
        XCTAssertNil(merge("MUSIC_U=u", musicHost, []))
        XCTAssertNil(merge("MUSIC_U=u", musicHost, ["this-is-not-a-pair", "=no-name"]))
        XCTAssertEqual(merge("MUSIC_U=u", musicHost, ["MUSIC_U=; Max-Age=0"]), "")
        XCTAssertEqual(
            merge("MUSIC_U=old", musicHost, ["this-is-not-a-pair", "=no-name", "MUSIC_U=new; Path=/"]),
            "MUSIC_U=new"
        )
        XCTAssertEqual(
            merge("MUSIC_U=a; a=1; a=2; b=3", musicHost, ["b=9"]),
            "MUSIC_U=a; a=2; b=9"
        )
    }

    func testCookieJarDeletionRules() {
        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c; NMTID=n", musicHost, ["__csrf=; Max-Age=0; Path=/"]),
            "MUSIC_U=u; NMTID=n"
        )
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=whatever; Max-Age=0"]), "MUSIC_U=u")
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; max-age=-1"]), "MUSIC_U=u")
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; MAX-AGE=120"]), "MUSIC_U=u; __csrf=x")
        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; Max-Age=120; Expires=Thu, 01 Jan 1970 00:00:00 GMT"]),
            "MUSIC_U=u; __csrf=x",
            "Max-Age 优先于 Expires"
        )
        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; Max-Age=not-a-number; Expires=Thu, 01 Jan 1970 00:00:00 GMT"]),
            "MUSIC_U=u"
        )

        // RFC 1123
        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; Expires=Thu, 01 Jan 1970 00:00:00 GMT"]),
            "MUSIC_U=u"
        )
        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; Expires=Fri, 01 Jan 2100 00:00:00 GMT"]),
            "MUSIC_U=u; __csrf=x"
        )
        // RFC 850：过期时间恰为 784111777000 ms，验证 <= nowMs 边界与整串消费
        let rfc850 = "Expires=Sunday, 06-Nov-94 08:49:37 GMT"
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; \(rfc850)"], now: 784_111_777_000), "MUSIC_U=u")
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; \(rfc850)"], now: 784_111_776_999), "MUSIC_U=u; __csrf=x")
        // asctime（含双空格补齐日字段）
        let asctime = "Expires=Sun Nov  6 08:49:37 1994"
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; \(asctime)"], now: 784_111_777_000), "MUSIC_U=u")
        XCTAssertEqual(merge("MUSIC_U=u; __csrf=c", musicHost, ["__csrf=x; \(asctime)"], now: 784_111_776_999), "MUSIC_U=u; __csrf=x")

        XCTAssertEqual(
            merge("MUSIC_U=u; __csrf=c", musicHost, [
                "__csrf=x; Expires=not-a-date",
                "__csrf2=y; Expires=",
                "__csrf3=z; Expires=Thu, 01 Jan 1970 00:00:00 GMT trailing",
                "__csrf4=w; Expires=Thu, 30 Feb 1970 00:00:00 GMT"
            ]),
            "MUSIC_U=u; __csrf=x; __csrf2=y; __csrf3=z; __csrf4=w"
        )
    }

    func testCookieJarDomainAndForeignHostRejection() {
        XCTAssertNil(merge("MUSIC_U=u", "ac.dun.163yun.com", ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", "music.163.com.evil.example", ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", "evilmusic.163.com", ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", "163.com", ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", nil, ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", "   ", ["MUSIC_U=stolen"]))
        XCTAssertNil(merge("MUSIC_U=u", musicHost, ["MUSIC_U=stolen; Domain=.evil.example; Path=/"]))
        XCTAssertNil(merge("MUSIC_U=u", musicHost, ["MUSIC_U=stolen; Domain=evil.music.163.com.evil.example"]))

        for host in [
            "music.163.com", "interface.music.163.com", "interface3.music.163.com",
            "interfacepc.music.163.com", "clientlog.music.163.com", "MUSIC.163.COM"
        ] {
            XCTAssertEqual(merge("MUSIC_U=old", host, ["MUSIC_U=new"]), "MUSIC_U=new", "host=\(host)")
        }
        XCTAssertEqual(
            merge("MUSIC_U=u", musicHost, ["MUSIC_U=new; Domain=music.163.com; Secure", "NMTID=1; HttpOnly"]),
            "MUSIC_U=new; NMTID=1"
        )
    }

    func testCookieJarCredentialPersistSessionAndKeyCount() {
        XCTAssertTrue(CookieJar.hasLoginCredential("MUSIC_U=u; __csrf=c"))
        XCTAssertTrue(CookieJar.hasLoginCredential("__csrf=c; MUSIC_U=u"))
        XCTAssertFalse(CookieJar.hasLoginCredential("MUSIC_U=; __csrf=c"))
        XCTAssertFalse(CookieJar.hasLoginCredential("__csrf=c"))
        XCTAssertFalse(CookieJar.hasLoginCredential(""))
        XCTAssertFalse(CookieJar.hasLoginCredential(nil))

        XCTAssertFalse(CookieJar.shouldPersist(currentCookie: nil, mergedCookie: "NMTID=nmt; _ntes_nuid=nu"))
        XCTAssertFalse(CookieJar.shouldPersist(currentCookie: "", mergedCookie: "NMTID=nmt"))
        XCTAssertTrue(CookieJar.shouldPersist(currentCookie: nil, mergedCookie: "MUSIC_U=u; NMTID=nmt"))
        XCTAssertTrue(CookieJar.shouldPersist(currentCookie: "MUSIC_U=old", mergedCookie: "MUSIC_U=new; NMTID=nmt"))
        XCTAssertTrue(CookieJar.shouldPersist(currentCookie: "MUSIC_U=old; NMTID=1", mergedCookie: "NMTID=1"))

        XCTAssertTrue(CookieJar.sameLoginSession("MUSIC_U=u; a=1", "MUSIC_U=u; b=2"))
        XCTAssertFalse(CookieJar.sameLoginSession("MUSIC_U=old", "MUSIC_U=new"))
        XCTAssertTrue(CookieJar.sameLoginSession(nil, ""))
        XCTAssertFalse(CookieJar.sameLoginSession("os=pc; appver=3.1", "MUSIC_U=u"))
        XCTAssertFalse(CookieJar.sameLoginSession("MUSIC_U=", "MUSIC_U=u"))

        XCTAssertEqual(CookieJar.keyCount("MUSIC_U=u; __csrf=c"), 2)
        XCTAssertEqual(CookieJar.keyCount("MUSIC_U=a=b"), 1)
        XCTAssertEqual(CookieJar.keyCount("MUSIC_U=a; MUSIC_U=b"), 1)
        XCTAssertEqual(CookieJar.keyCount(""), 0)
        XCTAssertEqual(CookieJar.keyCount(nil), 0)
    }

    func testClientIdentity() {
        XCTAssertEqual(ClientIdentity.os, "pc")
        XCTAssertEqual(ClientIdentity.appver, "3.0.6")
        XCTAssertEqual(ClientIdentity.osver, "10.0.19045")

        XCTAssertEqual(
            ClientIdentity.withIdentity(userCookie: "MUSIC_U=u; __csrf=c", deviceId: deviceId),
            "MUSIC_U=u; __csrf=c; os=pc; appver=3.0.6; osver=10.0.19045; deviceId=\(deviceId)"
        )
        XCTAssertEqual(
            ClientIdentity.withIdentity(userCookie: "MUSIC_U=u; os=android; appver=; __csrf=c; osver=x", deviceId: deviceId),
            "MUSIC_U=u; os=pc; appver=3.0.6; __csrf=c; osver=10.0.19045; deviceId=\(deviceId)"
        )
        XCTAssertEqual(
            ClientIdentity.withIdentity(userCookie: "MUSIC_U=u; deviceId=orig", deviceId: deviceId),
            "MUSIC_U=u; deviceId=orig; os=pc; appver=3.0.6; osver=10.0.19045"
        )
        XCTAssertEqual(
            ClientIdentity.withIdentity(userCookie: nil, deviceId: deviceId),
            "os=pc; appver=3.0.6; osver=10.0.19045; deviceId=\(deviceId)"
        )
        XCTAssertEqual(
            ClientIdentity.withIdentity(userCookie: "OS=linux; AppVer=1.0; DEVICEID=keep; flagonly", deviceId: deviceId),
            "OS=pc; AppVer=3.0.6; DEVICEID=keep; osver=10.0.19045"
        )
    }

    func testQrHeaderAndCookieEncoding() {
        let header = QrLoginProtocol.pcHeader(deviceId: deviceId, nowMs: nowMs, requestSuffix: 42)
        XCTAssertEqual(
            header.map(\.0),
            [
                "osver", "deviceId", "os", "appver", "versioncode", "mobilename",
                "buildver", "resolution", "__csrf", "channel", "requestId"
            ]
        )
        let dict = Dictionary(uniqueKeysWithValues: header)
        XCTAssertEqual(dict["osver"], "Microsoft-Windows-10-Professional-build-19045-64bit")
        XCTAssertEqual(dict["deviceId"], deviceId)
        XCTAssertEqual(dict["os"], "pc")
        XCTAssertEqual(dict["appver"], "3.1.17.204416")
        XCTAssertEqual(dict["versioncode"], "140")
        XCTAssertEqual(dict["mobilename"], "")
        XCTAssertEqual(dict["buildver"], "1700000000")
        XCTAssertEqual(dict["resolution"], "1920x1080")
        XCTAssertEqual(dict["__csrf"], "")
        XCTAssertEqual(dict["channel"], "netease")
        XCTAssertEqual(dict["requestId"], "1700000000000_0042")

        let padHeader = QrLoginProtocol.pcHeader(deviceId: deviceId, nowMs: 1, requestSuffix: 7)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: padHeader)["requestId"], "1_0007")

        XCTAssertEqual(
            QrLoginProtocol.cookieHeader([("os", "pc"), ("mobilename", ""), ("resolution", "1920x1080")]),
            "os=pc; mobilename=; resolution=1920x1080"
        )
        XCTAssertEqual(QrLoginProtocol.encodeComponent("-_.!~*'()"), "-_.!~*'()")
        XCTAssertEqual(QrLoginProtocol.encodeComponent("a b"), "a%20b")
        XCTAssertEqual(QrLoginProtocol.encodeComponent("中"), "%E4%B8%AD")
        XCTAssertEqual(QrLoginProtocol.encodeComponent("=;&"), "%3D%3B%26")
        XCTAssertEqual(
            QrLoginProtocol.qrContent(unikey: "UNIKEY123"),
            "https://music.163.com/login?codekey=UNIKEY123"
        )
        XCTAssertEqual(QrLoginProtocol.unikeyPath, "/api/login/qrcode/unikey")
        XCTAssertEqual(QrLoginProtocol.clientLoginPath, "/api/login/qrcode/client/login")
    }

    func testUnikeyAndClientLoginEnvelopeJSONExactStrings() throws {
        let unikeyEnv = QrLoginProtocol.unikeyEnvelopeJSON(deviceId: deviceId, nowMs: nowMs, requestSuffix: 42)
        let expectedUnikeyPayload = #"{"type":3,"e_r":false,"header":{"osver":"Microsoft-Windows-10-Professional-build-19045-64bit","deviceId":"0123456789abcdef0123456789abcdef","os":"pc","appver":"3.1.17.204416","versioncode":"140","mobilename":"","buildver":"1700000000","resolution":"1920x1080","__csrf":"","channel":"netease","requestId":"1700000000000_0042"}}"#
        XCTAssertEqual(unikeyEnv.payloadJson, expectedUnikeyPayload)
        XCTAssertEqual(unikeyEnv.cookie, QrLoginProtocol.cookieHeader(QrLoginProtocol.pcHeader(deviceId: deviceId, nowMs: nowMs, requestSuffix: 42)))

        let loginEnv = QrLoginProtocol.clientLoginEnvelopeJSON(
            unikey: "KEY\"X",
            deviceId: deviceId,
            nowMs: 1,
            requestSuffix: 0
        )
        let expectedLoginPayload = #"{"key":"KEY\"X","type":3,"e_r":false,"header":{"osver":"Microsoft-Windows-10-Professional-build-19045-64bit","deviceId":"0123456789abcdef0123456789abcdef","os":"pc","appver":"3.1.17.204416","versioncode":"140","mobilename":"","buildver":"0","resolution":"1920x1080","__csrf":"","channel":"netease","requestId":"1_0000"}}"#
        XCTAssertEqual(loginEnv.payloadJson, expectedLoginPayload)

        for payload in [unikeyEnv.payloadJson, loginEnv.payloadJson] {
            let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
            let typeNum = try XCTUnwrap(parsed["type"] as? NSNumber)
            XCTAssertNotEqual(CFGetTypeID(typeNum), CFBooleanGetTypeID(), "type 必须是数值而非布尔")
            XCTAssertEqual(typeNum.intValue, 3)
            let erNum = try XCTUnwrap(parsed["e_r"] as? NSNumber)
            XCTAssertEqual(CFGetTypeID(erNum), CFBooleanGetTypeID(), "e_r 必须是布尔")
            XCTAssertFalse(erNum.boolValue)
            XCTAssertTrue(payload.contains("\"type\":3"))
            XCTAssertTrue(payload.contains("\"e_r\":false"))
            XCTAssertTrue(payload.contains("\"header\":{\"osver\":"))
        }
    }

    func testOrgJSONEscapingChineseSlashAndControlChars() throws {
        let unikey = "密钥/abc</tag>\"\\\n\u{0001}\u{2028}"
        let env = QrLoginProtocol.clientLoginEnvelopeJSON(unikey: unikey, deviceId: deviceId, nowMs: nowMs, requestSuffix: 1)
        XCTAssertTrue(env.payloadJson.contains("密钥"), "中文不应被 \\u 转义")
        XCTAssertTrue(env.payloadJson.contains("密钥/abc"), "普通 / 不应被转义")
        XCTAssertTrue(env.payloadJson.contains("<\\/tag>"), "org.json 中 </ 的 / 应转义为 <\\/")
        XCTAssertTrue(env.payloadJson.contains("\\n\\u0001\\u2028"), "控制字符与 U+2028 按 org.json 转义")

        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(env.payloadJson.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["key"] as? String, unikey)
        let headerObj = try XCTUnwrap(parsed["header"] as? [String: Any])
        XCTAssertEqual(headerObj["deviceId"] as? String, deviceId)
    }

    func testOsxEnvelopeJSONOrderCookieVsHeaderAndLogsString() throws {
        let env = QrLoginProtocol.osxEnvelopeJSON(
            logsJsonString: #"[{"action":"startplay","json":{"id":123,"content":"id=中文/a"}}]"#,
            deviceId: deviceId,
            csrf: "CSRF",
            musicU: "MUSIC-U",
            musicA: "MUSIC-A",
            nowMs: nowMs,
            requestSuffix: 42
        )
        let expectedPayload = #"{"logs":"[{\"action\":\"startplay\",\"json\":{\"id\":123,\"content\":\"id=中文/a\"}}]","e_r":false,"header":{"osver":"15.5","deviceId":"0123456789abcdef0123456789abcdef","os":"osx","appver":"3.1.10.5100","versioncode":"140","mobilename":"","buildver":"1700000000","resolution":"1920x1080","__csrf":"CSRF","channel":"netease","requestId":"1700000000000_0042","MUSIC_U":"MUSIC-U","MUSIC_A":"MUSIC-A"}}"#
        XCTAssertEqual(env.payloadJson, expectedPayload)
        let expectedCookie = "osver=15.5; deviceId=\(deviceId); os=osx; appver=3.1.10.5100; versioncode=140; mobilename=; buildver=1700000000; resolution=1920x1080; __csrf=CSRF; channel=netease; requestId=1700000000000_0042; MUSIC_U=MUSIC-U; MUSIC_A=MUSIC-A"
        XCTAssertEqual(env.cookie, expectedCookie)

        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(env.payloadJson.utf8)) as? [String: Any])
        let logs = try XCTUnwrap(parsed["logs"] as? String)
        XCTAssertEqual(logs, #"[{"action":"startplay","json":{"id":123,"content":"id=中文/a"}}]"#)

        // 非 ASCII / 特殊字符：cookie 走 encodeURIComponent，JSON header 用原值
        let special = QrLoginProtocol.osxEnvelopeJSON(
            logsJsonString: "[]",
            deviceId: deviceId,
            csrf: "中 a=",
            musicU: nil,
            musicA: "",
            nowMs: 1,
            requestSuffix: 7
        )
        XCTAssertTrue(special.cookie.contains("__csrf=%E4%B8%AD%20a%3D"))
        XCTAssertFalse(special.cookie.contains("MUSIC_U"))
        XCTAssertFalse(special.cookie.contains("MUSIC_A"))
        XCTAssertTrue(special.payloadJson.contains("\"__csrf\":\"中 a=\""))
        XCTAssertFalse(special.payloadJson.contains("MUSIC_U"))
        XCTAssertFalse(special.payloadJson.contains("MUSIC_A"))

        let specialParsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(special.payloadJson.utf8)) as? [String: Any])
        let specialHeader = try XCTUnwrap(specialParsed["header"] as? [String: Any])
        XCTAssertEqual(specialHeader["__csrf"] as? String, "中 a=")
        XCTAssertEqual(specialHeader["requestId"] as? String, "1_0007")

        let osxHeader = QrLoginProtocol.osxHeader(
            deviceId: deviceId, csrf: "", musicU: "U", musicA: nil, nowMs: 1, requestSuffix: 7
        )
        XCTAssertEqual(osxHeader.last?.0, "MUSIC_U")
        XCTAssertEqual(osxHeader.map(\.0).suffix(2), ["requestId", "MUSIC_U"])
    }

    func testQrSessionCookie() {
        XCTAssertEqual(
            QrLoginProtocol.sessionCookie(fromSetCookies: [
                "MUSIC_U=; Path=/",
                "MUSIC_U=real; Path=/; HttpOnly",
                "__csrf=x; Path=/"
            ]),
            "MUSIC_U=real; __csrf=x"
        )
        XCTAssertEqual(
            QrLoginProtocol.sessionCookie(fromSetCookies: [
                "MUSIC_U=real; Path=/; HttpOnly",
                "MUSIC_U=; Path=/; Max-Age=0"
            ]),
            "MUSIC_U=real"
        )
        XCTAssertEqual(
            QrLoginProtocol.sessionCookie(fromSetCookies: [
                "MUSIC_U=a; Path=/",
                "MUSIC_U=b; Path=/",
                "NMTID=1; Path=/"
            ]),
            "MUSIC_U=b; NMTID=1"
        )
        XCTAssertNil(QrLoginProtocol.sessionCookie(fromSetCookies: []))
        XCTAssertNil(QrLoginProtocol.sessionCookie(fromSetCookies: ["NMTID=1; Path=/"]))
        XCTAssertNil(QrLoginProtocol.sessionCookie(fromSetCookies: ["MUSIC_U=; Path=/; Max-Age=0"]))
        XCTAssertNil(QrLoginProtocol.sessionCookie(fromSetCookies: ["XMUSIC_U=abc; Path=/"]))

        let cookie = QrLoginProtocol.sessionCookie(fromSetCookies: [
            "novalue; Path=/", "=bad; Path=/", "MUSIC_U=aa==; Path=/", "  __csrf=b  ; Path=/"
        ])
        XCTAssertEqual(cookie, "MUSIC_U=aa==; __csrf=b")
    }

    func testPlaybackItemDictionaryParsingRules() {
        let item1 = PlaybackItem(dictionary: ["url": NSNull(), "code": NSNull(), "fee": NSNull(), "level": "null"])
        XCTAssertNil(item1.url)
        XCTAssertEqual(item1.code, 200)
        XCTAssertEqual(item1.fee, 0)
        XCTAssertNil(item1.level)
        XCTAssertNil(item1.freeTrialInfo)
        XCTAssertNil(item1.freeTrialPrivilege)

        let item2 = PlaybackItem(dictionary: ["url": "", "freeTrialInfo": [:], "freeTrialPrivilege": [:]])
        XCTAssertNil(item2.url)
        XCTAssertEqual(item2.freeTrialInfo, FreeTrialInfo(start: 0, end: 0))
        XCTAssertEqual(
            item2.freeTrialPrivilege,
            FreeTrialPrivilege(resConsumable: false, userConsumable: false, cannotListenReason: nil, freeLimitTagType: nil)
        )

        let item3 = PlaybackItem(dictionary: [
            "url": "http://x/a.mp3",
            "code": 200,
            "fee": 1,
            "freeTrialInfo": ["start": 10, "end": 55, "fragmentType": -1] as [String: Any],
            "freeTrialPrivilege": ["cannotListenReason": NSNull(), "freeLimitTagType": ""] as [String: Any]
        ])
        XCTAssertEqual(item3.url, "http://x/a.mp3")
        XCTAssertEqual(item3.freeTrialInfo, FreeTrialInfo(start: 10, end: 55))
        XCTAssertNil(item3.freeTrialPrivilege?.cannotListenReason)
        XCTAssertNil(item3.freeTrialPrivilege?.freeLimitTagType)

        // freeTrialInfo 为 JSON 对象（含空对象 {}）时 non-nil，NSNull / 缺字段 / 非对象为 nil
        XCTAssertNil(PlaybackItem(dictionary: ["freeTrialInfo": NSNull()]).freeTrialInfo)
        XCTAssertNil(PlaybackItem(dictionary: [:]).freeTrialInfo)

        // item == nil 时 classifyPlayback 返回 unknown
        XCTAssertEqual(
            classifyPlayback(requestedLevel: "exhigh", sessionValid: false, item: nil, privilege: nil),
            .unavailable(reason: .unknown)
        )
    }

    func testDeriveVipAndSessionEdgeCases() {
        // data.now 缺省时使用 localNow
        let vipMissingNow: [String: Any] = [
            "code": 200,
            "data": [
                "associator": ["vipCode": 100, "expireTime": 2000]
            ] as [String: Any]
        ]
        XCTAssertEqual(
            deriveVip(response: vipMissingNow, localNow: 1500),
            .active(kind: .vip, expireAt: 2000)
        )
        XCTAssertEqual(
            deriveVip(response: vipMissingNow, localNow: 2500),
            .lapsed(kind: .vip, expireAt: 2000)
        )
        XCTAssertEqual(deriveVip(response: ["code": 200], localNow: 1000), .unknown)
        XCTAssertEqual(deriveVip(response: nil, localNow: 1000), .unknown)
        XCTAssertEqual(deriveVip(vipMissingNow, localNow: 1500), .active(kind: .vip, expireAt: 2000))
        XCTAssertEqual(deriveVip(nil as VipInfoResponse?, localNow: 1000), .unknown)
        XCTAssertEqual(deriveVip(nil as [String: Any]?, localNow: 1000), .unknown)

        // 账号字段回退：profile.userId -> account.id；nickname -> userName
        let acc: [String: Any] = [
            "code": 200,
            "account": ["id": 42, "userName": "u", "avatarUrl": "a1"],
            "profile": ["nickname": "nick"]
        ]
        let state = deriveSession(hasCookie: true, accountGet: acc, otherApiCode: nil)
        XCTAssertEqual(
            state,
            .valid(userId: 42, nickname: "nick", avatarUrl: "a1", vip: .unknown)
        )
        XCTAssertEqual(state.updatingVip(.none).vip, .none)
        XCTAssertEqual(
            deriveSession(hasCookie: false, accountGet: nil, otherApiCode: 301),
            .expired
        )
        // account/get 本身返回业务码 301（非 otherApiCode）→ 非 200 归 Unknown，与 Kotlin deriveSession 一致
        XCTAssertEqual(
            deriveSession(hasCookie: true, accountGet: ["code": 301] as [String: Any], otherApiCode: nil),
            .unknown
        )
        XCTAssertEqual(
            deriveSession(hasCookie: true, accountGet: nil, otherApiCode: nil),
            .unknown
        )
    }

    func testLrcParserBoundaries() {
        // 行中间时间戳不拆、原样保留
        XCTAssertEqual(
            LrcParser.parse("[00:01.00]hello [00:02.00]world"),
            [LrcLine(timeMs: 1000, text: "hello [00:02.00]world")]
        )
        // 无行首时间戳整行忽略
        XCTAssertEqual(LrcParser.parse("prefix [00:01.00]suffix"), [])
        // 4 位毫秒不匹配 [0-9]{2,3}
        XCTAssertEqual(LrcParser.parse("[00:00.1234]bad"), [])
        XCTAssertEqual(LrcParser.parse("[00:00.1]bad"), [])
        // 两位毫秒按 10ms，MM 不限制 59
        XCTAssertEqual(
            LrcParser.parse("[01:02.09]x"),
            [LrcLine(timeMs: 62090, text: "x")]
        )
        // 稳定排序：相同 timeMs 保持原出现顺序（跨行与单行多时间戳）
        let stable = LrcParser.parse("[00:01.00]first-a\n[00:01.00][00:01.00]second-b\n[00:00.50]early\n[00:01.00]third-c")
        XCTAssertEqual(
            stable,
            [
                LrcLine(timeMs: 500, text: "early"),
                LrcLine(timeMs: 1000, text: "first-a"),
                LrcLine(timeMs: 1000, text: "second-b"),
                LrcLine(timeMs: 1000, text: "second-b"),
                LrcLine(timeMs: 1000, text: "third-c")
            ]
        )
        // CRLF 与行首尾空白
        XCTAssertEqual(
            LrcParser.parse("  \r\n [00:05.5]  spaced text  \r\n"),
            []
        )
        XCTAssertEqual(
            LrcParser.parse("  [00:05.50]  spaced text  \r\n"),
            [LrcLine(timeMs: 5500, text: "spaced text")]
        )

        // merge：重复译文时间戳后者覆盖前者（associateBy），孤立译文忽略，保持原词顺序
        let merged = LrcParser.merge(
            lrc: "[00:02.00]b\n[00:01.00]a",
            tlyric: "[00:02.00]t2-old\n[00:02.00]t2-new\n[00:09.00]orphan"
        )
        XCTAssertEqual(
            merged,
            [
                LrcLine(timeMs: 1000, text: "a", translation: ""),
                LrcLine(timeMs: 2000, text: "b", translation: "t2-new")
            ]
        )
        XCTAssertEqual(LrcLine(timeMs: 1, text: "x").translation, "")
    }

    func testQueueExtraStateMachineSemantics() {
        // 注入确定性 shuffler
        var shuffled = QueueLogic<Int64>(
            queue: [10, 20, 30, 40],
            currentIndex: 1,
            mode: .shuffle,
            shuffler: { $0.reversed() }
        )
        XCTAssertEqual(shuffled.shuffledIndices, [1, 3, 2, 0])
        XCTAssertEqual(shuffled.shuffledPosition, 0)
        XCTAssertEqual(shuffled.next(), 40)
        XCTAssertEqual(shuffled.currentIndex, 3)
        XCTAssertEqual(shuffled.shuffledPosition, 1)
        XCTAssertEqual(shuffled.previous(), 20)
        XCTAssertEqual(shuffled.currentIndex, 1)
        XCTAssertEqual(shuffled.shuffledPosition, 0)

        // SHUFFLE 走到表尾再 next → 新一轮乱序（首项 == currentIndex，shuffledPosition == 0）
        _ = shuffled.next()
        _ = shuffled.next()
        _ = shuffled.next()
        XCTAssertEqual(shuffled.shuffledPosition, 3)
        XCTAssertEqual(shuffled.currentIndex, 0)
        let roundFirst = shuffled.next()
        XCTAssertEqual(roundFirst, 40)
        XCTAssertEqual(shuffled.currentIndex, shuffled.shuffledIndices[0])
        XCTAssertEqual(shuffled.shuffledPosition, 0)
        XCTAssertEqual(shuffled.currentSong, roundFirst)
        XCTAssertEqual(Set(shuffled.shuffledIndices), Set(0..<4))

        // SINGLE：自然结束重复当前曲；手动 next 前进
        var single = QueueLogic<Int64>(queue: [5, 6, 7], currentIndex: 1, mode: .single)
        XCTAssertEqual(single.next(natural: true), 6)
        XCTAssertEqual(single.currentIndex, 1)
        XCTAssertEqual(single.next(natural: false), 7)
        XCTAssertEqual(single.currentIndex, 2)

        // INFINITY：队尾 next 返回 nil、保持索引；中间可前进
        var inf = QueueLogic<Int64>(queue: [5, 6], currentIndex: 1, mode: .infinity)
        XCTAssertNil(inf.next())
        XCTAssertEqual(inf.currentIndex, 1)
        XCTAssertNil(inf.previous())

        // replace 空数组按 Kotlin replaceQueueAndPlay 不变；非空整队替换并重建 shuffle
        var replaceQ = QueueLogic<Int64>(queue: [1, 2], currentIndex: 1, mode: .shuffle)
        replaceQ.replace([])
        XCTAssertEqual(replaceQ.queue, [1, 2])
        replaceQ.replace([8, 9])
        XCTAssertEqual(replaceQ.queue, [8, 9])
        XCTAssertEqual(replaceQ.currentIndex, 0)
        XCTAssertEqual(replaceQ.shuffledIndices.count, 2)
        XCTAssertEqual(replaceQ.shuffledIndices.first, 0)
        XCTAssertEqual(replaceQ.shuffledPosition, 0)

        // 非法索引操作不改状态；SHUFFLE 修改后重建打乱表
        replaceQ.remove(at: 99)
        replaceQ.move(from: 0, to: 99)
        replaceQ.playFrom(-5)
        XCTAssertEqual(replaceQ.queue, [8, 9])
        XCTAssertEqual(replaceQ.currentIndex, 0)

        replaceQ.insertAllNext([9, 10])
        XCTAssertEqual(replaceQ.queue, [8, 9, 10])
        XCTAssertEqual(replaceQ.currentId, 8)
        XCTAssertEqual(replaceQ.shuffledIndices.first, replaceQ.currentIndex)
        XCTAssertEqual(replaceQ.shuffledPosition, 0)

        replaceQ.append(11)
        XCTAssertEqual(replaceQ.queue, [8, 9, 10, 11])
        XCTAssertEqual(replaceQ.currentId, 8)

        // mode 切到 shuffle 自动生成以当前索引开头的打乱表
        var cycleToShuffle = QueueLogic<Int64>(queue: [1, 2, 3], currentIndex: 2, mode: .cycle)
        cycleToShuffle.mode = .shuffle
        XCTAssertEqual(cycleToShuffle.shuffledIndices.first, 2)
        XCTAssertEqual(cycleToShuffle.shuffledPosition, 0)
    }
}
