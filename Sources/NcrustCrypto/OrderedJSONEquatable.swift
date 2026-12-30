import Foundation

extension OrderedJSON {
    public static func == (lhs: OrderedJSON, rhs: OrderedJSON) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null):
            return true
        case (.string(let a), .string(let b)):
            return a == b
        case (.int(let a), .int(let b)):
            return a == b
        case (.int64(let a), .int64(let b)):
            return a == b
        case (.double(let a), .double(let b)):
            return a == b
        case (.bool(let a), .bool(let b)):
            return a == b
        case (.array(let a), .array(let b)):
            return a == b
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            for ((ka, va), (kb, vb)) in zip(a, b) where ka != kb || va != vb {
                return false
            }
            return true
        default:
            return false
        }
    }
}
