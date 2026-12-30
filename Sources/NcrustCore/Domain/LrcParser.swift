import Foundation

public struct LrcLine: Equatable {
    public var timeMs: Int64
    public var text: String
    public var translation: String

    public init(timeMs: Int64, text: String, translation: String = "") {
        self.timeMs = timeMs
        self.text = text
        self.translation = translation
    }
}

public enum LrcParser {
    public static func parse(_ lrc: String) -> [LrcLine] {
        let normalized = lrc
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines: [LrcLine] = []

        for raw in normalized.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            var times: [Int64] = []
            var index = line.startIndex
            while let match = matchTimestamp(in: line, at: index) {
                times.append(match.timeMs)
                index = match.end
            }
            if times.isEmpty { continue }

            let text = String(line[index...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { continue }

            for time in times {
                lines.append(LrcLine(timeMs: time, text: text))
            }
        }

        return lines.enumerated().sorted { lhs, rhs in
            if lhs.element.timeMs != rhs.element.timeMs {
                return lhs.element.timeMs < rhs.element.timeMs
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    public static func merge(lrc: String, tlyric: String) -> [LrcLine] {
        let original = parse(lrc)
        let translated = parse(tlyric)
        var translations: [Int64: String] = [:]
        translations.reserveCapacity(translated.count)
        for line in translated {
            translations[line.timeMs] = line.text
        }
        return original.map { line in
            LrcLine(
                timeMs: line.timeMs,
                text: line.text,
                translation: translations[line.timeMs] ?? ""
            )
        }
    }

    private static func matchTimestamp(
        in line: String,
        at start: String.Index
    ) -> (end: String.Index, timeMs: Int64)? {
        var i = start

        func nextChar() -> Character? {
            guard i < line.endIndex else { return nil }
            let c = line[i]
            i = line.index(after: i)
            return c
        }

        guard nextChar() == "[" else { return nil }
        guard let m1 = nextChar(), isAsciiDigit(m1), let m2 = nextChar(), isAsciiDigit(m2) else { return nil }
        guard nextChar() == ":" else { return nil }
        guard let s1 = nextChar(), isAsciiDigit(s1), let s2 = nextChar(), isAsciiDigit(s2) else { return nil }

        let minutes = Int64(String([m1, m2])) ?? 0
        let seconds = Int64(String([s1, s2])) ?? 0

        guard let separator = nextChar() else { return nil }
        if separator == "]" {
            return (i, minutes * 60_000 + seconds * 1_000)
        }
        guard separator == "." else { return nil }

        var digits = ""
        digits.reserveCapacity(3)
        while let c = nextChar() {
            if isAsciiDigit(c) {
                digits.append(c)
                continue
            }
            guard c == "]", digits.count == 2 || digits.count == 3, let value = Int(digits) else {
                return nil
            }
            let ms = digits.count == 2 ? value * 10 : value
            return (i, minutes * 60_000 + seconds * 1_000 + Int64(ms))
        }
        return nil
    }

    private static func isAsciiDigit(_ c: Character) -> Bool {
        guard let value = c.asciiValue else { return false }
        return value >= 48 && value <= 57
    }
}
