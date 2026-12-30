import Foundation

public enum QualityLadder {
    public static let levels: [String] = [
        "standard", "higher", "exhigh", "lossless", "hires", "jyeffect", "dolby"
    ]

    private static let retryOrder: [String] = [
        "dolby", "jyeffect", "hires", "lossless", "exhigh", "higher", "standard"
    ]

    private static let flacTiers: Set<String> = ["lossless", "hires", "jyeffect"]

    public static func indexOf(_ level: String?) -> Int {
        guard let level else { return -1 }
        return levels.firstIndex(of: level) ?? -1
    }

    public static func ladder(level: String, supportsFlac: Bool) -> [String] {
        let sequence: [String]
        switch level {
        case "dolby": sequence = ["dolby", "hires", "lossless", "exhigh", "higher", "standard"]
        case "jyeffect": sequence = ["jyeffect", "lossless", "exhigh", "higher", "standard"]
        case "hires": sequence = ["hires", "lossless", "exhigh", "higher", "standard"]
        case "lossless": sequence = ["lossless", "exhigh", "higher", "standard"]
        case "exhigh": sequence = ["exhigh", "higher", "standard"]
        case "higher": sequence = ["higher", "standard"]
        case "standard": sequence = ["standard"]
        default: sequence = [level, "lossless", "exhigh", "higher", "standard"]
        }
        guard !supportsFlac else { return sequence }
        return sequence.filter { !flacTiers.contains($0) }
    }

    public static func retryNext(currentLevel: String) -> String? {
        let idx = retryOrder.firstIndex(of: currentLevel) ?? -1
        if idx >= 0 && idx < retryOrder.count - 1 {
            return retryOrder[idx + 1]
        }
        if idx < 0 {
            return "lossless"
        }
        return nil
    }

    public static func preferenceLevel(index: Int) -> String {
        guard levels.indices.contains(index) else { return "lossless" }
        return levels[index]
    }
}
