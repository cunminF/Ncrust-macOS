import Foundation
import NcrustCore
import NcrustCrypto

public let matchSampleRate = 8000
public let defaultMatchDurationSeconds = 3
public let supportedMatchDurations = [3, 6]

public enum MatchSourceMode: String, CaseIterable, Equatable {
    case systemAudio
    case microphone

    public var displayName: String {
        switch self {
        case .systemAudio: return "系统内录（Mac 正在播放的声音）"
        case .microphone: return "麦克风外录"
        }
    }
}

public enum MatchErrorKind: String, Equatable {
    case noPermission = "NO_PERMISSION"
    case microphone = "MICROPHONE"
    case silentInput = "SILENT_INPUT"
    case fingerprint = "FINGERPRINT"
    case network = "NETWORK"
    case service = "SERVICE"
}

public enum MatchDurationError: Error, Equatable {
    case unsupported(Int)
}

public struct RawAudioMatch: Equatable {
    public var songId: Int64
    public var title: String
    public var artistText: String
    public var albumText: String
    public var startTimeMs: Int64

    public init(songId: Int64, title: String, artistText: String, albumText: String, startTimeMs: Int64) {
        self.songId = songId
        self.title = title
        self.artistText = artistText
        self.albumText = albumText
        self.startTimeMs = startTimeMs
    }
}

public struct MatchedTrack: Equatable, Identifiable {
    public var song: Song
    public var startTimeMs: Int64
    public var id: Int64 { song.id }

    public init(song: Song, startTimeMs: Int64) {
        self.song = song
        self.startTimeMs = startTimeMs
    }
}

public struct AudioMatchServiceError: Error, Equatable {
    public let serviceCode: Int
    public init(serviceCode: Int) { self.serviceCode = serviceCode }
}

public enum AudioMatchProtocol {
    public static let matchEndpoint = "https://interface.music.163.com/api/music/audio/match"
    public static let sampleCountPerSecond = 8000

    public static func expectedSampleCount(_ durationSeconds: Int) throws -> Int {
        guard supportedMatchDurations.contains(durationSeconds) else {
            throw MatchDurationError.unsupported(durationSeconds)
        }
        return durationSeconds * sampleCountPerSecond
    }

    public static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq = 0.0
        for v in samples {
            let d = Double(v)
            sumSq += d * d
        }
        return (sumSq / Double(samples.count)).squareRoot()
    }

    public static func isSilentInput(_ samples: [Float]) -> Bool {
        rms(samples) < 0.0008
    }

    /// 小端序 Float32 字节转标准 Base64（对齐 Android ByteBuffer LITTLE_ENDIAN + Base64.NO_WRAP）。
    public static func packSamplesBase64(_ samples: [Float]) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(samples.count * 4)
        for sample in samples {
            var bits = sample.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { raw in
                bytes.append(contentsOf: raw)
            }
        }
        return Data(bytes).base64EncodedString(options: [])
    }

    /// 构建 audio/match GET URL。`rawdata` 用 Java URLEncoder 规则编码（`+`→`%2B`、`/`→`%2F`、`=`→`%3D`），
    /// 不能依赖 URLComponents.queryItems（它默认不编码 `+`，会把 Base64 的 `+` 变成空格）。
    public static func buildMatchURL(fingerprint: String, durationSeconds: Int) throws -> URL {
        _ = try expectedSampleCount(durationSeconds)
        let rawdataEncoded = javaURLEncodeLikeAndroid(fingerprint)
        let urlString = "\(matchEndpoint)?sessionId=0123456789abcdef&algorithmCode=shazam_v2&duration=\(durationSeconds)&rawdata=\(rawdataEncoded)&times=1&decrypt=1"
        guard let url = URL(string: urlString) else {
            throw AudioMatchServiceError(serviceCode: -1)
        }
        return url
    }

    public static func parseMatchResponse(_ body: String) throws -> [RawAudioMatch] {
        guard let data = body.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AudioMatchServiceError(serviceCode: -1)
        }
        let code = (root["code"] as? NSNumber)?.intValue ?? -1
        guard code == 200 else { throw AudioMatchServiceError(serviceCode: code) }
        let dataObj = root["data"] as? [String: Any]
        guard let results = dataObj?["result"] as? [[String: Any]] else { return [] }

        var out: [RawAudioMatch] = []
        var seen = Set<Int64>()
        for item in results {
            guard let song = item["song"] as? [String: Any] else { continue }
            let id = (song["id"] as? NSNumber)?.int64Value ?? 0
            guard id > 0, !seen.contains(id) else { continue }
            seen.insert(id)

            let artistArr = (song["artists"] as? [[String: Any]]) ?? (song["ar"] as? [[String: Any]])
            let names = (artistArr ?? []).compactMap { a -> String? in
                let name = (a["name"] as? String) ?? ""
                return name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name
            }.joined(separator: "、")

            let albumObj = (song["album"] as? [String: Any]) ?? (song["al"] as? [String: Any])
            let albumText = (albumObj?["name"] as? String) ?? ""
            let title = (song["name"] as? String) ?? ""
            let startTimeRaw = (item["startTime"] as? NSNumber)?.int64Value ?? 0

            out.append(RawAudioMatch(
                songId: id,
                title: title,
                artistText: names,
                albumText: albumText,
                startTimeMs: max(0, startTimeRaw)
            ))
            if out.count >= 5 { break }
        }
        return out
    }
}

private func javaURLEncodeLikeAndroid(_ value: String) -> String {
    javaFormEncodeComponent(value)
}
