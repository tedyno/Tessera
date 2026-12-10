import Foundation
import NIOCore
import PostgresNIO

/// Binary wire format → the text psql would show.
///
/// PostgresNIO asks the server for every result column in *binary* format, and
/// only ships Swift decoders for a handful of types. Everything else arrives as
/// raw `*_send` output, which must be parsed here, or it ends up on screen as
/// UTF-8-interpreted garbage. All functions are pure and internal for tests.
extension PostgresDriver {

    /// Renders one binary-format value of `type`. Never fails: a value nothing
    /// here understands comes back as UTF-8 text when it is clean text (enums,
    /// `citext`, domains over text…) and as `\x…` hex otherwise.
    ///
    /// `nested` renders an element of an array, range or record the way the
    /// server spells it there (`t`/`f` rather than the grid's `true`/`false`).
    static func binaryText(_ type: PostgresDataType, _ bytes: ByteBuffer, nested: Bool = false) -> String {
        if nested, type == .bool, let byte = bytes.getInteger(at: bytes.readerIndex, as: UInt8.self) {
            return byte != 0 ? "t" : "f"
        }
        return knownBinaryText(type, bytes)
            ?? arrayText(bytes)
            ?? recordText(bytes)
            ?? cleanUTF8(bytes)
            ?? byteaHex(bytes.readableBytesView)
    }

    /// Text for types with a fixed OID this file can decode; `nil` for the rest.
    private static func knownBinaryText(_ type: PostgresDataType, _ bytes: ByteBuffer) -> String? {
        var buffer = bytes
        switch type {
        case .bool, .int2, .int4, .int8, .float4, .float8, .numeric, .uuid,
             .timestamp, .timestamptz, .date, .text, .varchar, .bpchar, .name, .char,
             .json, .jsonb:
            return decodedText(type, bytes)
        case .time:
            return buffer.readInteger(endianness: .big, as: Int64.self).map(timeOfDay(micros:))
        case .timetz:
            guard let micros = buffer.readInteger(endianness: .big, as: Int64.self),
                  let zone = buffer.readInteger(endianness: .big, as: Int32.self) else { return nil }
            // The wire carries seconds WEST of UTC; display convention is the opposite sign.
            return timeOfDay(micros: micros) + zoneOffset(seconds: -Int(zone))
        case .interval:
            guard let micros = buffer.readInteger(endianness: .big, as: Int64.self),
                  let days = buffer.readInteger(endianness: .big, as: Int32.self),
                  let months = buffer.readInteger(endianness: .big, as: Int32.self) else { return nil }
            return intervalText(micros: micros, days: Int(days), months: Int(months))
        case .bytea:
            return byteaHex(bytes.readableBytesView)
        case .inet, .cidr:
            return inetText(Array(bytes.readableBytesView))
        case .macaddr, .macaddr8:
            return macaddrText(Array(bytes.readableBytesView))
        case .oid, .regproc, .regclass, .regtype, .regnamespace, .regrole, .xid, .cid,
             .regprocedure, .regoper, .regoperator, .regconfig, .regdictionary,
             .regcollation:
            // OIDs and their aliases send the bare unsigned OID; resolving a
            // reg* name would need a query.
            guard bytes.readableBytes == 4 else { return nil }
            return buffer.readInteger(endianness: .big, as: UInt32.self).map { String($0) }
        case .xid8:
            guard bytes.readableBytes == 8 else { return nil }
            return buffer.readInteger(endianness: .big, as: UInt64.self).map { String($0) }
        case .pgLSN:
            guard bytes.readableBytes == 8,
                  let lsn = buffer.readInteger(endianness: .big, as: UInt64.self) else { return nil }
            return lsnText(lsn)
        case .tid:
            guard bytes.readableBytes == 6,
                  let block = buffer.readInteger(endianness: .big, as: UInt32.self),
                  let offset = buffer.readInteger(endianness: .big, as: UInt16.self) else { return nil }
            return "(\(block),\(offset))"
        case .money:
            guard bytes.readableBytes == 8,
                  let cents = buffer.readInteger(endianness: .big, as: Int64.self) else { return nil }
            return moneyText(cents: cents)
        case .bit, .varbit:
            return bitText(Array(bytes.readableBytesView))
        case .point, .lseg, .path, .box, .polygon, .line, .circle:
            return geometryText(type, Array(bytes.readableBytesView))
        case .int2vector, .oidvector:
            // Array wire layout, but `1 2 3` as text.
            return arrayElements(bytes).map { parsed in
                parsed.elements.map { $0 ?? "NULL" }.joined(separator: " ")
            }
        case .tsvector:
            return tsvectorText(Array(bytes.readableBytesView))
        case .jsonpath:
            // A version byte (1) followed by the text.
            guard buffer.readInteger(as: UInt8.self) == 1 else { return nil }
            return buffer.readString(length: buffer.readableBytes)
        default:
            if let element = rangeElementType[type.rawValue] {
                return rangeText(bytes, element: element)
            }
            if let range = multirangeRangeType[type.rawValue] {
                return multirangeText(bytes, range: range)
            }
            return nil
        }
    }

    /// Types PostgresNIO already decodes; reuse its decoders.
    private static func decodedText(_ type: PostgresDataType, _ bytes: ByteBuffer) -> String? {
        let cell = PostgresCell(bytes: bytes, dataType: type, format: .binary,
                                columnName: "", columnIndex: 0)
        do {
            switch type {
            case .bool: return try cell.decode(Bool.self) ? "true" : "false"
            case .int2: return String(try cell.decode(Int16.self))
            case .int4: return String(try cell.decode(Int32.self))
            case .int8: return String(try cell.decode(Int64.self))
            case .float4: return String(try cell.decode(Float.self))
            case .float8: return String(try cell.decode(Double.self))
            case .numeric: return try cell.decode(Decimal.self).description
            // Postgres renders UUIDs lowercase; Swift's uuidString is uppercase.
            case .uuid: return try cell.decode(UUID.self).uuidString.lowercased()
            case .timestamp, .timestamptz, .date:
                // Reuse one format style — `Date.ISO8601Format()` builds a fresh one
                // per call, which adds up over a timestamp-heavy result.
                return try cell.decode(Date.self).formatted(iso8601Style)
            default: return try cell.decode(String.self)
            }
        } catch {
            return nil
        }
    }

    /// Valid UTF-8 without control characters (tab/newline/CR allowed), else `nil`.
    private static func cleanUTF8(_ bytes: ByteBuffer) -> String? {
        let raw = bytes.readableBytesView
        guard !raw.contains(where: { $0 < 0x20 && $0 != 0x09 && $0 != 0x0a && $0 != 0x0d || $0 == 0x7f }),
              let text = String(validating: raw, as: UTF8.self) else { return nil }
        return text
    }

    // MARK: Arrays

    /// Generic `array_send` layout → `array_out` text. Self-describing (it
    /// carries the element OID), so arrays of any element type work, including
    /// ones with OIDs only known at runtime (enum arrays). Returns `nil` unless
    /// the bytes parse exactly as an array.
    static func arrayText(_ bytes: ByteBuffer) -> String? {
        guard let parsed = arrayElements(bytes) else { return nil }
        guard !parsed.dimensions.isEmpty else { return "{}" }
        let delimiter: Character = parsed.elementType == PostgresDataType.box.rawValue ? ";" : ","
        let quoted = parsed.elements.map { $0.map { arrayQuote($0, delimiter: delimiter) } ?? "NULL" }

        var prefix = ""
        if parsed.dimensions.contains(where: { $0.lowerBound != 1 }) {
            prefix = parsed.dimensions
                .map { "[\($0.lowerBound):\($0.lowerBound + $0.length - 1)]" }
                .joined() + "="
        }
        var index = 0
        func nest(_ depth: Int) -> String {
            var parts: [String] = []
            for _ in 0..<parsed.dimensions[depth].length {
                if depth == parsed.dimensions.count - 1 {
                    parts.append(quoted[index])
                    index += 1
                } else {
                    parts.append(nest(depth + 1))
                }
            }
            return "{" + parts.joined(separator: String(delimiter)) + "}"
        }
        return prefix + nest(0)
    }

    private struct ParsedArray {
        var elementType: UInt32
        var dimensions: [(length: Int, lowerBound: Int)]
        /// Rendered elements in row-major order; `nil` is SQL NULL.
        var elements: [String?]
    }

    private static func arrayElements(_ bytes: ByteBuffer) -> ParsedArray? {
        var buffer = bytes
        guard let ndim = buffer.readInteger(endianness: .big, as: Int32.self), (0...6).contains(ndim),
              let hasNull = buffer.readInteger(endianness: .big, as: Int32.self), hasNull == 0 || hasNull == 1,
              let elementType = buffer.readInteger(endianness: .big, as: UInt32.self), elementType != 0
        else { return nil }
        var dimensions: [(length: Int, lowerBound: Int)] = []
        var count = 1
        for _ in 0..<ndim {
            guard let length = buffer.readInteger(endianness: .big, as: Int32.self), length >= 0,
                  let lowerBound = buffer.readInteger(endianness: .big, as: Int32.self)
            else { return nil }
            dimensions.append((Int(length), Int(lowerBound)))
            count *= Int(length)
            // Every element costs at least its 4-byte length word.
            guard count <= buffer.readableBytes / 4 + 1 else { return nil }
        }
        if ndim == 0 { count = 0 }
        var elements: [String?] = []
        elements.reserveCapacity(count)
        for _ in 0..<count {
            guard let length = buffer.readInteger(endianness: .big, as: Int32.self) else { return nil }
            if length == -1 {
                guard hasNull == 1 else { return nil }
                elements.append(nil)
                continue
            }
            guard length >= 0, let slice = buffer.readSlice(length: Int(length)) else { return nil }
            elements.append(binaryText(PostgresDataType(elementType), slice, nested: true))
        }
        guard buffer.readableBytes == 0 else { return nil }
        return ParsedArray(elementType: elementType, dimensions: dimensions, elements: elements)
    }

    /// `array_out` quoting: double-quote when the element is empty, spells NULL,
    /// or contains braces, quotes, backslashes, the delimiter or whitespace.
    static func arrayQuote(_ text: String, delimiter: Character = ",") -> String {
        let needsQuotes = text.isEmpty
            || text.caseInsensitiveCompare("NULL") == .orderedSame
            || text.contains { "{}\"\\".contains($0) || $0 == delimiter || $0.isWhitespace }
        guard needsQuotes else { return text }
        var out = "\""
        for char in text {
            if char == "\"" || char == "\\" { out.append("\\") }
            out.append(char)
        }
        return out + "\""
    }

    // MARK: Records (composite types)

    /// `record_send` layout → `(a,b,)` text. Composite types other than
    /// `record` get runtime OIDs, so this is tried on unknown types; it only
    /// accepts bytes that parse exactly.
    static func recordText(_ bytes: ByteBuffer) -> String? {
        var buffer = bytes
        guard let count = buffer.readInteger(endianness: .big, as: Int32.self),
              count >= 0, Int(count) <= buffer.readableBytes / 8 else { return nil }
        var fields: [String] = []
        for _ in 0..<count {
            guard let type = buffer.readInteger(endianness: .big, as: UInt32.self), type != 0,
                  let length = buffer.readInteger(endianness: .big, as: Int32.self) else { return nil }
            if length == -1 { fields.append(""); continue }
            guard length >= 0, let slice = buffer.readSlice(length: Int(length)) else { return nil }
            fields.append(compositeQuote(binaryText(PostgresDataType(type), slice, nested: true),
                                         specials: "\"\\(),"))
        }
        guard buffer.readableBytes == 0 else { return nil }
        return "(" + fields.joined(separator: ",") + ")"
    }

    /// `record_out` / `range_bound_escape` quoting: quote when empty or when it
    /// contains a special or whitespace; quotes and backslashes are doubled.
    private static func compositeQuote(_ text: String, specials: String) -> String {
        guard text.isEmpty || text.contains(where: { specials.contains($0) || $0.isWhitespace })
        else { return text }
        var out = "\""
        for char in text {
            if char == "\"" || char == "\\" { out.append(char) }
            out.append(char)
        }
        return out + "\""
    }

    // MARK: Ranges

    private static let rangeElementType: [UInt32: PostgresDataType] = [
        PostgresDataType.int4Range.rawValue: .int4,
        PostgresDataType.numrange.rawValue: .numeric,
        PostgresDataType.tsrange.rawValue: .timestamp,
        PostgresDataType.tstzrange.rawValue: .timestamptz,
        PostgresDataType.daterange.rawValue: .date,
        PostgresDataType.int8Range.rawValue: .int8,
    ]

    private static let multirangeRangeType: [UInt32: PostgresDataType] = [
        PostgresDataType.int4multirange.rawValue: .int4Range,
        PostgresDataType.nummultirange.rawValue: .numrange,
        PostgresDataType.tsmultirange.rawValue: .tsrange,
        PostgresDataType.tstzmultirange.rawValue: .tstzrange,
        PostgresDataType.datemultirange.rawValue: .daterange,
        PostgresDataType.int8multirange.rawValue: .int8Range,
    ]

    /// `range_send` layout → `[lower,upper)` / `empty`.
    static func rangeText(_ bytes: ByteBuffer, element: PostgresDataType) -> String? {
        var buffer = bytes
        guard let flags = buffer.readInteger(as: UInt8.self) else { return nil }
        let empty: UInt8 = 0x01, lowerInclusive: UInt8 = 0x02, upperInclusive: UInt8 = 0x04
        let lowerInfinite: UInt8 = 0x08, upperInfinite: UInt8 = 0x10
        if flags & empty != 0 { return buffer.readableBytes == 0 ? "empty" : nil }

        func bound(infinite: Bool) -> String?? {
            if infinite { return .some(nil) }
            guard let length = buffer.readInteger(endianness: .big, as: Int32.self), length >= 0,
                  let slice = buffer.readSlice(length: Int(length)) else { return nil }
            return .some(compositeQuote(binaryText(element, slice, nested: true), specials: "\"\\()[],"))
        }
        guard let lower = bound(infinite: flags & lowerInfinite != 0),
              let upper = bound(infinite: flags & upperInfinite != 0),
              buffer.readableBytes == 0 else { return nil }
        return (flags & lowerInclusive != 0 ? "[" : "(") + (lower ?? "") + ","
            + (upper ?? "") + (flags & upperInclusive != 0 ? "]" : ")")
    }

    /// `multirange_send` layout → `{[1,3),[5,7)}`.
    static func multirangeText(_ bytes: ByteBuffer, range: PostgresDataType) -> String? {
        guard let element = rangeElementType[range.rawValue] else { return nil }
        var buffer = bytes
        guard let count = buffer.readInteger(endianness: .big, as: Int32.self), count >= 0 else { return nil }
        var parts: [String] = []
        for _ in 0..<count {
            guard let length = buffer.readInteger(endianness: .big, as: Int32.self), length >= 0,
                  let slice = buffer.readSlice(length: Int(length)),
                  let text = rangeText(slice, element: element) else { return nil }
            parts.append(text)
        }
        guard buffer.readableBytes == 0 else { return nil }
        return "{" + parts.joined(separator: ",") + "}"
    }

    // MARK: Network types

    /// `inet`/`cidr` wire layout (family, bits, is_cidr, length, address) →
    /// `172.19.0.1`, `10.0.0.0/8`, `::1`. `inet` shows the mask only when it is
    /// not full; `cidr` always shows it.
    static func inetText(_ bytes: [UInt8]) -> String? {
        guard bytes.count >= 4 else { return nil }
        let family = bytes[0], bits = Int(bytes[1]), isCIDR = bytes[2] != 0, length = Int(bytes[3])
        let address = Array(bytes.dropFirst(4))
        guard address.count == length else { return nil }
        let text: String
        let maxBits: Int
        switch (family, length) {
        case (2, 4):  // AF_INET
            text = address.map(String.init).joined(separator: ".")
            maxBits = 32
        case (3, 16):  // PGSQL_AF_INET6
            text = ipv6Text(address)
            maxBits = 128
        default:
            return nil
        }
        return isCIDR || bits != maxBits ? "\(text)/\(bits)" : text
    }

    /// RFC 5952-style IPv6 text, following Postgres' `inet_net_ntop`: the
    /// longest run of ≥2 zero groups becomes `::`, and `::a.b.c.d` /
    /// `::ffff:a.b.c.d` keep the embedded IPv4 dotted.
    static func ipv6Text(_ bytes: [UInt8]) -> String {
        let words = (0..<8).map { Int(bytes[2 * $0]) << 8 | Int(bytes[2 * $0 + 1]) }
        var best = (base: -1, length: 0), current = (base: -1, length: 0)
        for (i, word) in words.enumerated() {
            if word == 0 {
                current = current.base == -1 ? (i, 1) : (current.base, current.length + 1)
                if current.length > best.length { best = current }
            } else {
                current = (-1, 0)
            }
        }
        if best.length < 2 { best = (-1, 0) }

        var out = ""
        var i = 0
        while i < 8 {
            if i == best.base {
                out += "::"
                i += best.length
                continue
            }
            if i > 0 && !out.hasSuffix(":") { out += ":" }
            if i == 6 && best.base == 0 && (best.length == 6 || (best.length == 5 && words[5] == 0xffff)) {
                out += bytes[12...15].map(String.init).joined(separator: ".")
                break
            }
            out += String(words[i], radix: 16)
            i += 1
        }
        return out
    }

    /// `08:00:2b:01:02:03` for both `macaddr` (6 bytes) and `macaddr8` (8 bytes).
    static func macaddrText(_ bytes: [UInt8]) -> String? {
        guard bytes.count == 6 || bytes.count == 8 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    // MARK: Small scalar types

    /// `pg_lsn` → `16/B374D848`.
    static func lsnText(_ lsn: UInt64) -> String {
        String(format: "%X/%X", UInt32(truncatingIfNeeded: lsn >> 32), UInt32(truncatingIfNeeded: lsn))
    }

    /// `money` is an int64 in the currency's minor unit. The real output follows
    /// the server's `lc_monetary` (symbol, separators, decimals), which is not
    /// known here; show a plain two-decimal amount.
    static func moneyText(cents: Int64) -> String {
        let magnitude = cents.magnitude
        let sign = cents < 0 ? "-" : ""
        return "\(sign)\(magnitude / 100).\(String(format: "%02d", Int(magnitude % 100)))"
    }

    /// `bit`/`varbit` wire layout (int32 bit count, then packed bits) → `1010`.
    static func bitText(_ bytes: [UInt8]) -> String? {
        guard bytes.count >= 4 else { return nil }
        let bitCount = Int(Int32(bigEndian: bytes[0..<4].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }))
        let data = bytes.dropFirst(4)
        guard bitCount >= 0, data.count == (bitCount + 7) / 8 else { return nil }
        var out = ""
        out.reserveCapacity(bitCount)
        for i in 0..<bitCount {
            let byte = data[data.startIndex + i / 8]
            out.append(byte & (0x80 >> (i % 8)) != 0 ? "1" : "0")
        }
        return out
    }

    // MARK: Geometry

    /// Geometric types (all float8 on the wire) → Postgres' text forms.
    static func geometryText(_ type: PostgresDataType, _ bytes: [UInt8]) -> String? {
        var reader = ByteBuffer(bytes: bytes)
        func double() -> String? {
            reader.readInteger(endianness: .big, as: UInt64.self).map { floatText(Double(bitPattern: $0)) }
        }
        func point() -> String? {
            guard let x = double(), let y = double() else { return nil }
            return "(\(x),\(y))"
        }
        func points(_ count: Int) -> [String]? {
            guard count >= 0, count * 16 <= reader.readableBytes else { return nil }
            var out: [String] = []
            for _ in 0..<count {
                guard let p = point() else { return nil }
                out.append(p)
            }
            return out
        }
        let text: String?
        switch type {
        case .point:
            text = point()
        case .lseg:
            text = points(2).map { "[" + $0.joined(separator: ",") + "]" }
        case .box:
            text = points(2).map { $0.joined(separator: ",") }
        case .line:
            if let a = double(), let b = double(), let c = double() { text = "{\(a),\(b),\(c)}" } else { text = nil }
        case .circle:
            if let center = point(), let radius = double() { text = "<\(center),\(radius)>" } else { text = nil }
        case .path:
            guard let closed = reader.readInteger(as: UInt8.self),
                  let count = reader.readInteger(endianness: .big, as: Int32.self),
                  let list = points(Int(count)) else { return nil }
            text = (closed != 0 ? "(" : "[") + list.joined(separator: ",") + (closed != 0 ? ")" : "]")
        case .polygon:
            guard let count = reader.readInteger(endianness: .big, as: Int32.self),
                  let list = points(Int(count)) else { return nil }
            text = "(" + list.joined(separator: ",") + ")"
        default:
            return nil
        }
        return reader.readableBytes == 0 ? text : nil
    }

    /// float8 as Postgres prints it: shortest round-trip digits, no trailing `.0`.
    static func floatText(_ value: Double) -> String {
        if value.isNaN { return "NaN" }
        if value.isInfinite { return value < 0 ? "-Infinity" : "Infinity" }
        if value == value.rounded(), abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }

    // MARK: Full-text search

    /// `tsvectorsend` layout → `'cat':1A 'fat':2,3`.
    static func tsvectorText(_ bytes: [UInt8]) -> String? {
        var buffer = ByteBuffer(bytes: bytes)
        guard let count = buffer.readInteger(endianness: .big, as: Int32.self), count >= 0 else { return nil }
        var lexemes: [String] = []
        for _ in 0..<count {
            let view = buffer.readableBytesView
            guard let end = view.firstIndex(of: 0),
                  let lexeme = buffer.readString(length: end - view.startIndex) else { return nil }
            buffer.moveReaderIndex(forwardBy: 1)
            guard let positions = buffer.readInteger(endianness: .big, as: UInt16.self) else { return nil }
            var text = "'" + lexeme.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "''") + "'"
            var parts: [String] = []
            for _ in 0..<positions {
                guard let entry = buffer.readInteger(endianness: .big, as: UInt16.self) else { return nil }
                let weight = ["", "C", "B", "A"][Int(entry >> 14)]
                parts.append("\(entry & 0x3fff)\(weight)")
            }
            if !parts.isEmpty { text += ":" + parts.joined(separator: ",") }
            lexemes.append(text)
        }
        guard buffer.readableBytes == 0 else { return nil }
        return lexemes.joined(separator: " ")
    }
}
