import Foundation
import NcrustCrypto

/// 对齐 Android `PlayReporter`：clientlog + eapi + os=osx 身份，每首歌 startplay + play 各一次。
public enum PlayReportEncoder {
    public static func startplayLogs(songId: Int64, sourceId: String = "") -> String {
        encode(action: "startplay", fields: [
            ("id", .int64(songId)),
            ("type", .string("song")),
            ("mainsite", .string("1")),
            ("mainsiteWeb", .string("1")),
            ("content", .string("id=\(sourceId)"))
        ])
    }

    public static func playLogs(songId: Int64, playedMs: Int64, sourceId: String = "", isWifi: Bool = true) -> String {
        encode(action: "play", fields: [
            ("download", .int(0)),
            ("end", .string("playend")),
            ("id", .int64(songId)),
            ("sourceId", .string(sourceId)),
            ("time", .int64(playedMs / 1000)),
            ("type", .string("song")),
            ("wifi", .int(isWifi ? 0 : 1)),
            ("source", .string("list")),
            ("mainsite", .string("1")),
            ("mainsiteWeb", .string("1")),
            ("content", .string("id=\(sourceId)"))
        ])
    }

    public static func reachedCompletion(positionMs: Int64, durationMs: Int64) -> Bool {
        durationMs > 0 && Double(positionMs) / Double(durationMs) >= 0.8
    }

    private static func encode(action: String, fields: [(String, OrderedJSON)]) -> String {
        let json: OrderedJSON = .array([
            .object([
                ("action", .string(action)),
                ("json", .object(fields))
            ])
        ])
        return json.toJSONString()
    }
}
