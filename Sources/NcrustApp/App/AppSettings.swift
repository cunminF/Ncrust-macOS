import Foundation
import NcrustNetwork

public struct AppSettings: Equatable, Codable {
    /// 7 级音质偏好索引：0 standard, 1 higher, 2 exhigh, 3 lossless, 4 hires, 5 jyeffect, 6 dolby。
    public var qualityIndex: Int
    public var showLyricsTranslation: Bool
    /// 无缝衔接（opt-in，默认 false，严格遵循上游规则：缺省不视为开启）。
    public var gaplessPlayback: Bool
    /// VIP 试听片段是否允许播放（默认 true，对齐 vip_trial_playback=true）。
    public var trialPlaybackEnabled: Bool
    public var volume: Double
    /// 歌单管理（实验）：对齐上游 playlist_management_enabled，新装缺省 false，未做真实写入验收前不默认开启。
    public var playlistManagementEnabled: Bool

    public init(
        qualityIndex: Int = 3,
        showLyricsTranslation: Bool = true,
        gaplessPlayback: Bool = false,
        trialPlaybackEnabled: Bool = true,
        volume: Double = 0.85,
        playlistManagementEnabled: Bool = false
    ) {
        self.qualityIndex = min(6, max(0, qualityIndex))
        self.showLyricsTranslation = showLyricsTranslation
        self.gaplessPlayback = gaplessPlayback
        self.trialPlaybackEnabled = trialPlaybackEnabled
        self.volume = min(1.0, max(0.0, volume))
        self.playlistManagementEnabled = playlistManagementEnabled
    }

    enum CodingKeys: String, CodingKey {
        case qualityIndex, showLyricsTranslation, gaplessPlayback, trialPlaybackEnabled, volume, playlistManagementEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            qualityIndex: try c.decodeIfPresent(Int.self, forKey: .qualityIndex) ?? 3,
            showLyricsTranslation: try c.decodeIfPresent(Bool.self, forKey: .showLyricsTranslation) ?? true,
            gaplessPlayback: try c.decodeIfPresent(Bool.self, forKey: .gaplessPlayback) ?? false,
            trialPlaybackEnabled: try c.decodeIfPresent(Bool.self, forKey: .trialPlaybackEnabled) ?? true,
            volume: try c.decodeIfPresent(Double.self, forKey: .volume) ?? 0.85,
            playlistManagementEnabled: try c.decodeIfPresent(Bool.self, forKey: .playlistManagementEnabled) ?? false
        )
    }

    public static func load(from url: URL) -> AppSettings {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    public func save(to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? AppPaths.writePrivateData(data, to: url)
        }
    }
}
