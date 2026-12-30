import Foundation

/// 保持插入顺序的 JSON 值，序列化规则对齐 Java `org.json.JSONObject.toString()`：
/// 不转义 `/` 与非 ASCII 字符（中文按原样 UTF-8 输出），仅转义引号、反斜杠、控制字符，
/// 以及紧跟在 `<` 后面的 `/`。布尔和数值保留原生类型，不会把 `3` 变成 `"3"`。
public indirect enum OrderedJSON: Equatable {
    case null
    case string(String)
    case int(Int)
    case int64(Int64)
    case double(Double)
    case bool(Bool)
    case array([OrderedJSON])
    case object([(String, OrderedJSON)])

    public func toJSONString() -> String {
        switch self {
        case .null:
            return "null"
        case .string(let s):
            return Self.quote(s)
        case .int(let v):
            return String(v)
        case .int64(let v):
            return String(v)
        case .double(let d):
            if d.isFinite, d.rounded() == d, abs(d) < 1e15 {
                return String(Int64(d))
            }
            return String(d)
        case .bool(let b):
            return b ? "true" : "false"
        case .array(let items):
            return "[" + items.map { $0.toJSONString() }.joined(separator: ",") + "]"
        case .object(let pairs):
            let body = pairs.map { (k, v) in "\(Self.quote(k)):\(v.toJSONString())" }.joined(separator: ",")
            return "{\(body)}"
        }
    }

    public static func quote(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.count + 2)
        out.append("\"")
        var prev: Character?
        for ch in s {
            switch ch {
            case "\"":
                out.append("\\\"")
            case "\\":
                out.append("\\\\")
            case "\u{08}":
                out.append("\\b")
            case "\u{0C}":
                out.append("\\f")
            case "\n":
                out.append("\\n")
            case "\r":
                out.append("\\r")
            case "\t":
                out.append("\\t")
            case "/":
                if prev == "<" { out.append("\\") }
                out.append("/")
            default:
                if ch.unicodeScalars.first.map({ $0.value < 0x20 }) == true {
                    let hex = String(format: "\\u%04x", ch.unicodeScalars.first!.value)
                    out.append(hex)
                } else {
                    out.append(ch)
                }
            }
            prev = ch
        }
        out.append("\"")
        return out
    }
}

/// JavaScript `encodeURIComponent` 等价实现（保留 A-Za-z0-9-_.!~*'()，其余 %XX 大写）。
public func jsEncodeURIComponent(_ value: String) -> String {
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    let hex = Array("0123456789ABCDEF")
    var out = String()
    for byte in value.utf8 {
        let c = Character(UnicodeScalar(byte))
        if byte < 0x80, allowed.contains(c) {
            out.append(c)
        } else {
            out.append("%")
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
    }
    return out
}

/// Java `URLEncoder.encode(s, "UTF-8")` / WHATWG form 编码等价实现：
/// 空格 → `+`，`*` 与 `-_.` 保留，`~` 转义为 `%7E`，其余非保留字节 %XX 大写。
public func javaFormEncodeComponent(_ value: String) -> String {
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._")
    let hex = Array("0123456789ABCDEF")
    var out = String()
    for byte in value.utf8 {
        if byte == 0x20 {
            out.append("+")
            continue
        }
        let c = Character(UnicodeScalar(byte))
        if byte < 0x80, allowed.contains(c) {
            out.append(c)
        } else {
            out.append("%")
            out.append(hex[Int(byte >> 4)])
            out.append(hex[Int(byte & 0x0F)])
        }
    }
    return out
}
