import Foundation
import Security
import NcrustCore

/// 对齐 Android `RetrofitClient` + `CookieManager` + `CookieJarStore` 的 Cookie 与登录代数管理：
/// - 响应侧 Set-Cookie 轮换只改变化键、落盘，但不自增 `loginEpoch`，也不清 xeapi 内存会话；
/// - 只有显式登录/退出（`replaceCookie`）才自增 `loginEpoch`；
/// - 登录失效只由上层把状态翻成 Expired，绝不在这里自动清 cookie（issue #45 规则）。
public final class CookieSession {
    private let lock = NSLock()
    private let directory: URL
    private let cookieFile: URL
    private let stateFile: URL

    private var _cookie: String?
    private var _loginEpoch: Int = 0
    private var _deviceId: String
    private var _wasLoggedIn: Bool = false

    public init(directory: URL? = nil, initialDeviceId: String? = nil) {
        let dir = directory ?? AppPaths.supportDirectory
        AppPaths.ensureDirectory(dir, mode: 0o700)
        self.directory = dir
        self.cookieFile = dir.appendingPathComponent("cookie.txt")
        self.stateFile = dir.appendingPathComponent("device_state.json")

        var storedState: [String: Any] = [:]
        if let data = try? Data(contentsOf: stateFile),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            storedState = obj
        }

        if let initialDeviceId, initialDeviceId.count == 32 {
            self._deviceId = initialDeviceId
        } else if let saved = storedState["deviceId"] as? String, saved.count == 32 {
            self._deviceId = saved
        } else {
            self._deviceId = Self.randomHex32()
        }

        let storedCookie = try? String(contentsOf: cookieFile, encoding: .utf8)
        let trimmed = storedCookie?.trimmingCharacters(in: .whitespacesAndNewlines)
        self._cookie = (trimmed?.isEmpty == false) ? trimmed : nil

        self._wasLoggedIn = (storedState["wasLoggedIn"] as? Bool) ?? CookieJar.hasLoginCredential(self._cookie)
        if CookieJar.hasLoginCredential(self._cookie), !self._wasLoggedIn {
            self._wasLoggedIn = true
        }
        persistDeviceStateLocked()
    }

    public var cookie: String? {
        lock.lock(); defer { lock.unlock() }
        return _cookie
    }

    public var deviceId: String {
        lock.lock(); defer { lock.unlock() }
        return _deviceId
    }

    public var loginEpoch: Int {
        lock.lock(); defer { lock.unlock() }
        return _loginEpoch
    }

    public var wasLoggedIn: Bool {
        lock.lock(); defer { lock.unlock() }
        return _wasLoggedIn || CookieJar.hasLoginCredential(_cookie)
    }

    public var hasLoginCredential: Bool {
        CookieJar.hasLoginCredential(cookie)
    }

    /// 显式登录或退出（会自增 loginEpoch；退出传 nil 并 resetWasLoggedIn=true）。
    public func replaceCookie(_ newCookie: String?, explicitLogout: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        _cookie = (newCookie?.isEmpty == false) ? newCookie : nil
        _loginEpoch += 1
        if explicitLogout {
            _wasLoggedIn = false
        } else if CookieJar.hasLoginCredential(_cookie) {
            _wasLoggedIn = true
        }
        persistCookieLocked()
        persistDeviceStateLocked()
    }

    /// 响应侧 Set-Cookie 轮换捕获：只在发送请求所用 Cookie 与当前会话 `MUSIC_U` 一致时合并。
    public func applySetCookies(host: String?, requestCookie: String?, setCookieHeaders: [String]) {
        guard !setCookieHeaders.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard CookieJar.sameLoginSession(requestCookie, _cookie) else { return }
        guard let merged = CookieJar.merge(currentCookie: _cookie, host: host, setCookieHeaders: setCookieHeaders) else { return }
        guard CookieJar.shouldPersist(currentCookie: _cookie, mergedCookie: merged) else { return }
        _cookie = merged.isEmpty ? nil : merged
        persistCookieLocked()
    }

    public func csrfToken() -> String? {
        guard let cookie = self.cookie else { return nil }
        for part in cookie.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("__csrf=") {
                return String(trimmed.dropFirst("__csrf=".count))
            }
        }
        return nil
    }

    private func persistCookieLocked() {
        if let cookie = _cookie, !cookie.isEmpty {
            try? AppPaths.writePrivateData(Data(cookie.utf8), to: cookieFile)
        } else {
            try? FileManager.default.removeItem(at: cookieFile)
        }
    }

    private func persistDeviceStateLocked() {
        let obj: [String: Any] = ["deviceId": _deviceId, "wasLoggedIn": _wasLoggedIn]
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) {
            try? AppPaths.writePrivateData(data, to: stateFile)
        }
    }

    private static func randomHex32() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
