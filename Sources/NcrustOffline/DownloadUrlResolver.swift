import Foundation
import NcrustCore
import NcrustNetwork

public enum ResolvedDownload: Equatable {
    case success(url: URL, ext: String, mime: String, level: String, br: Int64, size: Int64)
    case failure(kind: DownloadErrorKind, detail: String?)
}

public final class DownloadUrlResolver: Sendable {
    private let client: NcmAPIClient
    private let path = "/eapi/song/enhance/player/url/v1"

    public init(client: NcmAPIClient) {
        self.client = client
    }

    public func resolve(songId: Int64, privilege: SongPrivilege?, mode: DownloadQualityMode) async -> ResolvedDownload {
        let sessionValid = client.cookieSession.hasLoginCredential
        var sawTrial = false
        var sawBadContainer = false
        var lastNetworkError = false
        var lastCode = -1

        for tryLevel in mode.ladder {
            do {
                let fields = buildPayload(songId: songId, level: tryLevel)
                let response = try await client.eapiPost(path: path, fields: fields, useInterface: true)
                guard response.isSuccess else {
                    lastNetworkError = true
                    continue
                }
                guard let root = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] else {
                    lastNetworkError = true
                    continue
                }
                guard let data = root["data"] as? [Any], !data.isEmpty else {
                    lastCode = optInt(root["code"], default: -1)
                    continue
                }
                guard let obj = data[0] as? [String: Any] else {
                    lastNetworkError = true
                    continue
                }
                lastCode = optInt(obj["code"], default: -1)
                if lastCode != 200 { continue }

                guard let urlString = optNonNullString(obj["url"]), let url = URL(string: urlString) else {
                    continue
                }
                let level = optNonNullString(obj["level"]) ?? tryLevel

                var normalized = obj
                normalized["url"] = urlString
                normalized["code"] = lastCode
                normalized["level"] = level
                let item = PlaybackItem(dictionary: normalized)

                let entitlement = classifyPlayback(
                    requestedLevel: tryLevel,
                    sessionValid: sessionValid,
                    item: item,
                    privilege: privilege
                )
                if case .full = entitlement {
                } else {
                    sawTrial = true
                    continue
                }

                let typeString = (obj["type"] as? String) ?? ""
                guard let ext = DownloadFormatVerifier.expectedExtForType(typeString) else {
                    sawBadContainer = true
                    continue
                }
                if mode == .losslessOnly && ext != "flac" {
                    sawBadContainer = true
                    continue
                }

                return .success(
                    url: url,
                    ext: ext,
                    mime: ext == "flac" ? "audio/flac" : "audio/mpeg",
                    level: level,
                    br: optInt64(obj["br"], default: 0),
                    size: optInt64(obj["size"], default: 0)
                )
            } catch {
                lastNetworkError = true
            }
        }

        if sawTrial {
            return .failure(kind: .trialOnly, detail: nil)
        }
        if sawBadContainer {
            return .failure(
                kind: mode == .losslessOnly ? .qualityUnavailable : .containerUnsupported,
                detail: nil
            )
        }
        if mode == .losslessOnly {
            return .failure(kind: .qualityUnavailable, detail: nil)
        }
        if lastNetworkError {
            return .failure(kind: .network, detail: nil)
        }
        return .failure(kind: .qualityUnavailable, detail: "code=\(lastCode)")
    }

    private func buildPayload(songId: Int64, level: String) -> [(String, String)] {
        let requestId = Int.random(in: 20_000_000...30_000_000)
        let configHeader = "{\"os\":\"pc\",\"appver\":\"\",\"osver\":\"\",\"deviceId\":\"pyncm!\",\"requestId\":\"\(requestId)\"}"
        return [
            ("ids", "[\(songId)]"),
            ("level", level),
            ("encodeType", (level == "lossless" || level == "hires") ? "flac" : "mp3"),
            ("header", configHeader)
        ]
    }

    private func optNonNullString(_ value: Any?) -> String? {
        guard let s = value as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return (!trimmed.isEmpty && s != "null") ? s : nil
    }

    private func optInt(_ value: Any?, default fallback: Int) -> Int {
        Int(optInt64(value, default: Int64(fallback)))
    }

    private func optInt64(_ value: Any?, default fallback: Int64) -> Int64 {
        guard let value, !(value is NSNull) else { return fallback }
        if value is Bool { return fallback }
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) ?? fallback }
        return fallback
    }
}
