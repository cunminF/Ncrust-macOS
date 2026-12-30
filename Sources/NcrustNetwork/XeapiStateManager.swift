import Foundation
import NcrustCrypto
import NcrustCore

/// xeapi Android 身份指纹（UA、x-appver、cookie osver/device 字段、公钥 appVersion 同源）。
public enum XeapiIdentity {
    public static let appVersion = "9.5.61"
    public static let appVersionSuffix = "260802021928"
    public static let buildNo = "9005061"
    public static let os = "android"
    /// 使用自洽的固定 Android 14 设备画像，避免「UA 一个版本、系统版本号另一个版本」的异常组合。
    public static let osVersion = "14"
    public static let model = "SM-S9210"
    public static let brand = "samsung"
    public static let resolution = "1080x2400"

    public static let userAgent = "NeteaseMusic/\(appVersion).\(appVersionSuffix)(\(buildNo));Dalvik/2.1.0 (Linux; U; Android \(osVersion); \(model) Build/UP1A.231005.007)"

    public static func deviceCookies() -> [(String, String)] {
        [
            ("mobilename", javaFormEncodeComponent(model)),
            ("brand", javaFormEncodeComponent(brand)),
            ("resolution", javaFormEncodeComponent(resolution)),
            ("versioncode", buildNo)
        ]
    }
}

actor XeapiStateManager {
    private let directory: URL
    private let keyFile: URL
    private let deviceId: String
    private let transport: NcmTransport
    private let onSetCookies: (String?, String?, [String]) -> Void

    private var cachedKeyState: XeapiCrypto.KeyState?
    private var keyStale = false
    private var inFlightKeyTask: Task<XeapiCrypto.KeyState, Error>?
    private var session: XeapiCrypto.Session?

    private static let fallbackKeyTTLms: Int64 = 12 * 60 * 60 * 1000

    init(
        directory: URL,
        deviceId: String,
        transport: NcmTransport,
        onSetCookies: @escaping (String?, String?, [String]) -> Void
    ) {
        self.directory = directory
        self.keyFile = directory.appendingPathComponent("xeapi_keystate.json")
        self.deviceId = deviceId
        self.transport = transport
        self.onSetCookies = onSetCookies

        if let data = try? Data(contentsOf: keyFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let pk = jString(obj["publicKey"]), !pk.isEmpty,
           let sk = jString(obj["sk"]), !sk.isEmpty {
            self.cachedKeyState = XeapiCrypto.KeyState(
                publicKey: pk,
                version: XeapiStateManager.timestampText(obj["version"]) ?? "",
                sk: sk,
                nextUpdateTime: jInt64(obj["nextUpdateTime"], default: 0) ?? 0
            )
        }
    }

    func currentSession() -> XeapiCrypto.Session? { session }

    func updateSession(id: String?, key: String?) {
        guard let id, !id.isEmpty, let key, !key.isEmpty else { return }
        session = XeapiCrypto.Session(id: id, key: key)
    }

    func clearSession() {
        session = nil
    }

    func invalidateKeyState() {
        keyStale = true
    }


    /// JSON 数值（NSNumber）或字符串时间戳转十进制字符串（NcmTransport.jString 只接 String，数值 timestamp 会漏成 nil）。
    static func timestampText(_ value: Any?) -> String? {
        if let s = value as? String, !s.isEmpty { return s }
        if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return String(n.int64Value) }
        return nil
    }

    func ensureKeyState() async throws -> XeapiCrypto.KeyState {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if !keyStale, let cached = cachedKeyState, nowMs < cached.nextUpdateTime {
            return cached
        }
        if let running = inFlightKeyTask {
            return try await running.value
        }

        let transport = self.transport
        let deviceId = self.deviceId
        let oldVersion = cachedKeyState?.version ?? ""
        let cookieCapture = self.onSetCookies

        let task = Task<XeapiCrypto.KeyState, Error> {
            let nonce = String((0..<16).map { _ in String(Int.random(in: 0..<10)) }.joined())
            let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
            let pairs: [(String, String)] = [
                ("appVersion", XeapiIdentity.appVersion),
                ("currentKeyVersion", oldVersion),
                ("deviceId", deviceId),
                ("nonce", nonce),
                ("os", "android"),
                ("requestType", "active"),
                ("signature", XeapiCrypto.sign(timestamp: timestamp, nonce: nonce)),
                ("t1", ""),
                ("t2", ""),
                ("timestamp", timestamp),
                ("uid", "")
            ]
            let formBody = XeapiCrypto.formEncode(pairs)
            let url = URL(string: "https://interface.music.163.com/api/bsr/sk/get")!
            let cookieHeader = "deviceId=\(deviceId)"
            let response = try await transport.send(
                method: "POST",
                url: url,
                headers: [
                    ("Content-Type", "application/x-www-form-urlencoded;charset=utf-8"),
                    ("User-Agent", XeapiIdentity.userAgent),
                    ("Cookie", cookieHeader)
                ],
                body: Data(formBody.utf8),
                timeout: 20
            )
            cookieCapture(url.host, cookieHeader, response.setCookies)
            guard response.isSuccess else {
                throw NcmAPIError.httpStatus(response.statusCode, "xeapi 公钥接口")
            }
            let root = try NcmTransport.jsonObject(response.data)
            guard jInt(root["code"], default: -1) == 200 else {
                throw NcmAPIError.businessCode(jInt(root["code"], default: -1) ?? -1, "xeapi 公钥接口")
            }
            guard let data = root["data"] as? [String: Any] else {
                throw NcmAPIError.invalidResponse("xeapi 公钥响应缺少 data")
            }
            let respTimestamp = XeapiStateManager.timestampText(data["timestamp"]) ?? ""
            let expectedSig = XeapiCrypto.sign(timestamp: respTimestamp, nonce: nonce)
            guard jString(data["signature"]) == expectedSig else {
                throw NcmAPIError.invalidResponse("xeapi 公钥响应验签失败")
            }
            let encrypted = jString(data["encryptedData"]) ?? ""
            let decryptedText = try XeapiCrypto.decryptPublicKey(encrypted)
            guard let stateData = decryptedText.data(using: .utf8),
                  let stateObj = try JSONSerialization.jsonObject(with: stateData) as? [String: Any],
                  let publicKey = jString(stateObj["publicKey"]), !publicKey.isEmpty,
                  let sk = jString(stateObj["sk"]), !sk.isEmpty else {
                throw NcmAPIError.invalidResponse("xeapi 公钥解密后缺少 publicKey/sk")
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let declaredNext = jInt64(stateObj["nextUpdateTime"], default: 0) ?? 0
            let next = declaredNext > nowMs ? declaredNext : (nowMs + 12 * 60 * 60 * 1000)
            return XeapiCrypto.KeyState(
                publicKey: publicKey,
                version: XeapiStateManager.timestampText(stateObj["version"]) ?? "",
                sk: sk,
                nextUpdateTime: next
            )
        }

        inFlightKeyTask = task
        do {
            let state = try await task.value
            cachedKeyState = state
            keyStale = false
            inFlightKeyTask = nil
            persistKeyState(state)
            return state
        } catch {
            inFlightKeyTask = nil
            throw error
        }
    }

    private func persistKeyState(_ state: XeapiCrypto.KeyState) {
        let obj: [String: Any] = [
            "publicKey": state.publicKey,
            "version": state.version,
            "sk": state.sk,
            "nextUpdateTime": state.nextUpdateTime
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? AppPaths.writePrivateData(data, to: keyFile)
        }
    }
}
