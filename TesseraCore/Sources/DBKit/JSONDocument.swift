import Foundation

/// A JSON document as it was written: members in their order, repeated keys kept, and
/// numbers as text. `JSONSerialization` keeps one of two equal keys — and MariaDB's
/// plans list every joined table under the same one.
indirect enum JSONDocument: Equatable {
    struct Member: Equatable {
        var key: String
        var value: JSONDocument
    }

    case object([Member])
    case array([JSONDocument])
    case string(String)
    case number(String)
    case bool(Bool)
    case null

    /// Deeper than any real document, shallow enough to walk recursively.
    static let depthLimit = 512

    /// Nil for text that isn't one complete JSON value, or is larger than `limit`.
    init?(_ text: String, limit: Int = JSONText.sizeLimit) {
        guard let scan = JSONText.scan(text, limit: limit), scan.isValid else { return nil }
        let units = Array(text.utf16)
        var open: [(members: [Member], elements: [JSONDocument], isObject: Bool, key: String)] = []
        var root: JSONDocument?

        func add(_ value: JSONDocument) {
            guard !open.isEmpty else { root = value; return }
            let top = open.count - 1
            if open[top].isObject {
                open[top].members.append(Member(key: open[top].key, value: value))
            } else {
                open[top].elements.append(value)
            }
        }

        for token in scan.tokens {
            let range = token.range.lowerBound..<token.range.upperBound
            switch token.kind {
            case .objectKey: open[open.count - 1].key = Self.unescaped(units[range])
            case .string: add(.string(Self.unescaped(units[range])))
            case .number: add(.number(String(decoding: units[range], as: UTF16.self)))
            case .bool: add(.bool(units[range.lowerBound] == UInt16(UInt8(ascii: "t"))))
            case .null: add(.null)
            case .punctuation:
                switch UInt8(truncatingIfNeeded: units[range.lowerBound]) {
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    guard open.count < Self.depthLimit else { return nil }
                    open.append(([], [], units[range.lowerBound] == UInt16(UInt8(ascii: "{")), ""))
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    let closed = open.removeLast()
                    add(closed.isObject ? .object(closed.members) : .array(closed.elements))
                default: break
                }
            }
        }
        guard let root else { return nil }
        self = root
    }

    /// The text of a string token, which the scanner has already checked.
    private static func unescaped(_ token: ArraySlice<UInt16>) -> String {
        let body = token.dropFirst().dropLast()
        let backslash = UInt16(UInt8(ascii: "\\"))
        guard body.contains(backslash) else { return String(decoding: body, as: UTF16.self) }
        var out: [UInt16] = []
        var index = body.startIndex
        while index < body.endIndex {
            guard body[index] == backslash else {
                out.append(body[index])
                index += 1
                continue
            }
            let escape = UInt8(truncatingIfNeeded: body[index + 1])
            index += 2
            switch escape {
            case UInt8(ascii: "b"): out.append(8)
            case UInt8(ascii: "f"): out.append(12)
            case UInt8(ascii: "n"): out.append(10)
            case UInt8(ascii: "r"): out.append(13)
            case UInt8(ascii: "t"): out.append(9)
            case UInt8(ascii: "u"):
                out.append(UInt16(String(decoding: body[index..<index + 4], as: UTF16.self), radix: 16) ?? 0xFFFD)
                index += 4
            default: out.append(UInt16(escape))
            }
        }
        return String(decoding: out, as: UTF16.self)
    }

    var members: [Member] {
        if case .object(let members) = self { members } else { [] }
    }

    /// The value of the first member called `key`.
    subscript(key: String) -> JSONDocument? { members.first { $0.key == key }?.value }

    var isObject: Bool { if case .object = self { true } else { false } }

    var string: String? { if case .string(let text) = self { text } else { nil } }

    /// A number, also one written as a string.
    var double: Double? {
        switch self {
        case .number(let text), .string(let text): Double(text)
        default: nil
        }
    }

    /// The text of anything but a container or `null`.
    var scalarText: String? {
        switch self {
        case .string(let text), .number(let text): text
        case .bool(let flag): flag ? "true" : "false"
        case .object, .array, .null: nil
        }
    }
}
