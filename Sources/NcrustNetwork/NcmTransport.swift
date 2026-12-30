import Foundation
import NcrustCrypto

public enum AppPaths {
    public static var supportDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["NCRUST_SUPPORT_DIR"], !custom.isEmpty {
            return ensureDirectory(URL(fileURLWithPath: custom, isDirectory: true), mode: 0o700)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return ensureDirectory(base.appendingPathComponent("Ncrust", isDirectory: true), mode: 0o700)
    }

    public static var cacheDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["NCRUST_CACHE_DIR"], !custom.isEmpty {
            return ensureDirectory(URL(fileURLWithPath: custom, isDirectory: true), mode: 0o755)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        return ensureDirectory(base.appendingPathComponent("Ncrust", isDirectory: true), mode: 0o755)
    }

    public static var defaultMusicDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["NCRUST_MUSIC_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Ncrust", isDirectory: true)
    }

    @discardableResult
    public static func ensureDirectory(_ url: URL, mode: Int16 = 0o700) -> URL {
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(mode)]
        )
        return url
    }

    public static func writePrivateData(_ data: Data, to url: URL) throws {
        ensureDirectory(url.deletingLastPathComponent(), mode: 0o700)
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

public enum NcmAPIError: LocalizedError {
    case httpStatus(Int, String)
    case businessCode(Int, String)
    case emptyResponse(String)
    case invalidResponse(String)
    case antiCheatUnavailable
    case xeapiDecryptFailed
    case noPlayableURL

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let detail):
            return "HTTP 错误 \(code)\(detail.isEmpty ? "" : "：\(detail)")"
        case .businessCode(let code, let detail):
            return "接口返回 code=\(code)\(detail.isEmpty ? "" : "（\(detail)）")"
        case .emptyResponse(let what):
            return "\(what)：空响应"
        case .invalidResponse(let what):
            return "\(what)：响应格式无法解析"
        case .antiCheatUnavailable:
            return "反作弊 token 获取失败，本次写入未提交（保留待同步）"
        case .xeapiDecryptFailed:
            return "xeapi 响应解密失败（不会自动重放写入）"
        case .noPlayableURL:
            return "所有音质档位均无可播放地址"
        }
    }
}

public struct RawHTTPResponse {
    public let statusCode: Int
    public let url: URL?
    public let data: Data
    public let headers: [String: String]
    public let setCookies: [String]

    public var isSuccess: Bool { (200..<300).contains(statusCode) }

    public func headerValue(_ name: String) -> String? {
        let lower = name.lowercased()
        for (k, v) in headers where k.lowercased() == lower {
            return v
        }
        return nil
    }

    public var bodyText: String {
        String(data: data, encoding: .utf8) ?? ""
    }
}

private final class RedirectBlocker: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class NcmTransport {
    let defaultSession: URLSession
    private let noRedirectSession: URLSession
    private let redirectBlocker = RedirectBlocker()

    public init(session: URLSession? = nil) {
        if let session {
            self.defaultSession = session
            self.noRedirectSession = session
        } else {
            let config = URLSessionConfiguration.default
            config.httpCookieStorage = nil
            config.httpCookieAcceptPolicy = .never
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 120
            config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 128 * 1024 * 1024)
            self.defaultSession = URLSession(configuration: config)

            let writeConfig = config.copy() as! URLSessionConfiguration
            writeConfig.timeoutIntervalForRequest = 20
            self.noRedirectSession = URLSession(
                configuration: writeConfig,
                delegate: redirectBlocker,
                delegateQueue: nil
            )
        }
    }

    public func send(
        method: String,
        url: URL,
        headers: [(String, String)] = [],
        body: Data? = nil,
        timeout: TimeInterval = 30,
        allowRedirects: Bool = true
    ) async throws -> RawHTTPResponse {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        let session = allowRedirects ? defaultSession : noRedirectSession
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw NcmAPIError.invalidResponse("非 HTTP 响应")
        }
        var headerMap: [String: String] = [:]
        var rawSetCookies: [String] = []
        for (key, value) in http.allHeaderFields {
            let name = String(describing: key)
            let text = String(describing: value)
            if name.lowercased() == "set-cookie" {
                rawSetCookies.append(text)
            } else {
                headerMap[name] = text
            }
        }
        let cookies = rawSetCookies.flatMap { Self.splitSetCookieHeader($0) }
        return RawHTTPResponse(
            statusCode: http.statusCode,
            url: http.url ?? url,
            data: data,
            headers: headerMap,
            setCookies: cookies
        )
    }

    /// URLSession 可能把多条 Set-Cookie 合并成一个逗号分隔字符串；只在逗号后紧跟 `token=` 处切分，
    /// 避免切坏 `Expires=Wed, 21 Oct ...`。
    static func splitSetCookieHeader(_ raw: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #",\s*(?=[A-Za-z0-9_\-]+=)"#) else {
            return [raw]
        }
        let nsRange = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        let matches = regex.matches(in: raw, range: nsRange)
        var result: [String] = []
        var lastEnd = raw.startIndex
        for m in matches {
            guard let range = Range(m.range, in: raw) else { continue }
            let piece = String(raw[lastEnd..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty { result.append(piece) }
            lastEnd = range.upperBound
        }
        let tail = String(raw[lastEnd...]).trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    public static func formBodyData(_ fields: [(String, String)]) -> Data {
        let text = fields.map { "\(javaURLEncode($0.0))=\(javaURLEncode($0.1))" }.joined(separator: "&")
        return Data(text.utf8)
    }

    static func javaURLEncode(_ value: String) -> String {
        javaFormEncodeComponent(value)
    }

    static func jsonObject(_ data: Data) throws -> [String: Any] {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NcmAPIError.invalidResponse("JSON 顶层不是对象")
        }
        return obj
    }

    static func jsonArray(_ data: Data) throws -> [[String: Any]] {
        guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return arr
    }
}

func jString(_ value: Any?) -> String? {
    if value == nil || value is NSNull { return nil }
    if let s = value as? String { return s }
    return nil
}

func jOptNonNullString(_ dict: [String: Any], _ key: String) -> String? {
    guard let s = jString(dict[key]), !s.isEmpty, s != "null" else { return nil }
    return s
}

func jInt(_ value: Any?, default fallback: Int? = nil) -> Int? {
    if value == nil || value is NSNull { return fallback }
    if let n = value as? NSNumber { return n.intValue }
    if let s = value as? String { return Int(s) ?? fallback }
    return fallback
}

func jInt64(_ value: Any?, default fallback: Int64? = nil) -> Int64? {
    if value == nil || value is NSNull { return fallback }
    if let n = value as? NSNumber { return n.int64Value }
    if let s = value as? String { return Int64(s) ?? fallback }
    return fallback
}

func jBool(_ value: Any?, default fallback: Bool? = nil) -> Bool? {
    if value == nil || value is NSNull { return fallback }
    if let n = value as? NSNumber { return n.boolValue }
    if let s = value as? String { return s == "true" || s == "1" }
    return fallback
}
