import Foundation

/// One key in a SCAN page: name, type, remaining TTL, and a cheap value glimpse.
public struct RedisKeyInfo: Sendable, Equatable {
    /// See `RedisCommandLine.keyName`.
    public var key: String
    /// Redis TYPE reply: string, list, set, zset, hash, stream, …
    public var type: String
    /// Seconds until expiry; nil when the key has no TTL.
    public var ttlSeconds: Int?
    /// Element count (HLEN/LLEN/SCARD/ZCARD/XLEN) or a string's byte length.
    public var size: Int?
    /// For string keys, the value's first bytes ("…"-suffixed when truncated).
    public var preview: String?

    public init(key: String, type: String, ttlSeconds: Int? = nil,
                size: Int? = nil, preview: String? = nil) {
        self.key = key
        self.type = type
        self.ttlSeconds = ttlSeconds
        self.size = size
        self.preview = preview
    }
}

/// The numeric database a Redis profile points at, held in `ConnectionProfile`
/// as text like every other engine's database field.
public enum RedisDatabaseIndex {
    /// Anything unparseable is refused rather than coerced: `Int(…) ?? 0` turned
    /// a typo — or a database *name* left over from another engine — into a
    /// silent connection to db0, where the user then browsed the wrong keyspace
    /// with nothing reported anywhere. Empty means the default, db0.
    public static func parse(_ text: String) throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }
        guard let index = Int(trimmed), index >= 0 else {
            throw DatabaseError.connectionFailed(
                "\"\(text)\" is not a Redis database index — use a number like 0.")
        }
        return index
    }

    /// Whether the connection form should accept the field as typed.
    public static func isValid(_ text: String) -> Bool {
        (try? parse(text)) != nil
    }
}

/// The key-value side of a Redis connection — what the key browser needs beyond
/// the plain command console.
public protocol KeyValueDriver: Sendable {
    /// One SCAN page: keys matching `pattern` from `cursor` ("0" starts), each
    /// enriched with TYPE and TTL. The returned cursor is "0" when done.
    func scanKeys(matching pattern: String, cursor: String,
                  count: Int) async throws -> (cursor: String, keys: [RedisKeyInfo])
    /// Deletes the keys, given by `RedisCommandLine.keyName`; returns how many existed.
    func deleteKeys(_ keys: [String]) async throws -> Int
}

public extension KeyValueDriver {
    /// A page's worth of matches, not a single SCAN.
    ///
    /// SCAN walks a slice of the keyspace per call and filters MATCH *after*
    /// picking it, so over a large keyspace a selective pattern returns empty
    /// pages for many cursors in a row. Issuing one SCAN per page therefore
    /// showed "no keys" for a filter that matches thousands, and left the user
    /// clicking "Load more" to find them.
    ///
    /// Keeps scanning until it has `target` keys or the cursor comes back to
    /// "0", but no more than `maxRounds` round trips — a pattern matching
    /// nothing at all must not stall the UI for the length of the keyspace.
    /// Stopping early just returns a non-"0" cursor, which the browser already
    /// presents as "there is more".
    func scanPage(matching pattern: String, cursor: String, target: Int,
                  maxRounds: Int = 20) async throws -> (cursor: String, keys: [RedisKeyInfo]) {
        var cursor = cursor
        var collected: [RedisKeyInfo] = []
        var seen = Set<String>()   // SCAN may return a key twice
        for _ in 0..<max(1, maxRounds) {
            let page = try await scanKeys(matching: pattern, cursor: cursor, count: target)
            collected += page.keys.filter { seen.insert($0.key).inserted }
            cursor = page.cursor
            if cursor == "0" || collected.count >= target { break }
        }
        return (cursor, collected)
    }
}

/// Pure helpers for the Redis console and key browser: command-line tokenizing,
/// key quoting, and the read command each key type opens with. No I/O — all of
/// this is unit-tested.
public enum RedisCommandLine {
    /// Splits a typed command line into arguments, redis-cli style: whitespace
    /// separates, double quotes group (with \\, \", \n, \r, \t, \a, \b and \xHH
    /// escapes), single quotes group literally (but for \'). Nil for an unbalanced
    /// quote — the caller should show an error rather than guess.
    public static func tokenize(_ line: String) -> [String]? {
        tokenizeBytes(line)?.map { String(decoding: $0, as: UTF8.self) }
    }

    /// The arguments as they go to the server: `\xHH` can spell what no text can.
    public static func tokenizeBytes(_ line: String) -> [[UInt8]]? {
        // By scalar: a combining mark after a quote would make one `Character` of both.
        let scalars = Array(line.unicodeScalars)
        var tokens: [[UInt8]] = []
        var current: [UInt8] = []
        var started = false
        var index = 0

        func append(_ scalar: Unicode.Scalar) { current.append(contentsOf: UTF8.encode(scalar)!) }
        func hexByte(at start: Int) -> UInt8? {
            guard start + 1 < scalars.count,
                  scalars[start].properties.isASCIIHexDigit, scalars[start + 1].properties.isASCIIHexDigit
            else { return nil }
            return UInt8(String(scalars[start]) + String(scalars[start + 1]), radix: 16)
        }

        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar.properties.isWhitespace {
                if started { tokens.append(current); current = []; started = false }
                continue
            }
            started = true
            guard scalar == "\"" || scalar == "'" else { append(scalar); continue }
            var closed = false
            while !closed, index < scalars.count {
                let inner = scalars[index]
                index += 1
                if inner == scalar {
                    closed = true
                } else if inner == "\\", scalar == "'" {
                    if index < scalars.count, scalars[index] == "'" { index += 1; append("'") } else { append(inner) }
                } else if inner == "\\" {
                    guard index < scalars.count else { return nil }
                    let escaped = scalars[index]
                    index += 1
                    switch escaped {
                    case "n": append("\n")
                    case "r": append("\r")
                    case "t": append("\t")
                    case "a": append("\u{7}")
                    case "b": append("\u{8}")
                    case "x":
                        if let byte = hexByte(at: index) { current.append(byte); index += 2 } else { append(escaped) }
                    default: append(escaped)
                    }
                } else {
                    append(inner)
                }
            }
            guard closed else { return nil }
        }
        if started { tokens.append(current) }
        return tokens
    }

    /// The command line the cursor sits on — the console's run unit for Redis,
    /// which has no semicolon-separated statements. `cursor` is a UTF-16 offset
    /// (what the editor reports), clamped into bounds.
    public static func lineUnderCursor(in text: String, cursor: Int) -> String {
        let ns = text as NSString
        let clamped = min(max(cursor, 0), ns.length)
        let range = ns.lineRange(for: NSRange(location: clamped, length: 0))
        return ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The run unit for ⌘↩: the cursor's own line, or — on a blank line — the
    /// nearest non-empty line above (the command the user just finished
    /// typing), falling back to the first one below. Mirrors how the SQL
    /// console resolves the statement adjacent to the caret rather than
    /// jumping to the top of the buffer.
    public static func commandNearCursor(in text: String, cursor: Int) -> String {
        let line = lineUnderCursor(in: text, cursor: cursor)
        if !line.isEmpty { return line }
        let ns = text as NSString
        let clamped = min(max(cursor, 0), ns.length)
        let before = ns.substring(to: clamped)
        if let previous = scriptLines(before).last { return previous }
        return scriptLines(ns.substring(from: clamped)).first ?? ""
    }

    /// A script's run units: one command per non-empty line.
    public static func scriptLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Quotes a key for use in a typed command line when it needs it. Line breaks are
    /// escaped: the console runs line by line, so a key's name could otherwise carry a
    /// command of its own.
    public static func quoteKey(_ key: String) -> String {
        let isPlain = !key.isEmpty && key.unicodeScalars.allSatisfy {
            !$0.properties.isWhitespace && $0 != "\"" && $0 != "'" && !needsEscape($0)
        }
        return isPlain ? key : quoted(Array(key.utf8))
    }

    private static func needsEscape(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }

    /// The bytes as one double-quoted argument; what isn't printable text becomes `\xHH`.
    static func quoted(_ bytes: [UInt8]) -> String { "\"" + escaped(bytes, quotes: true) + "\"" }

    /// The bytes as text, with `\xHH` for what isn't.
    public static func escaped(_ bytes: [UInt8], quotes: Bool = false) -> String {
        var out = ""
        var decoder = UTF8()
        var index = 0
        while index < bytes.count {
            var rest = bytes[index...].makeIterator()
            let scalar: Unicode.Scalar? = if case .scalarValue(let value) = decoder.decode(&rest) { value } else { nil }
            decoder = UTF8()
            if let scalar, !needsEscape(scalar) {
                if quotes, scalar == "\"" || scalar == "\\" { out += "\\" }
                out.unicodeScalars.append(scalar)
                index += UTF8.width(scalar)
                continue
            }
            let length = scalar.map(UTF8.width) ?? 1
            for byte in bytes[index..<(index + length)] {
                switch byte {
                case 0x0A: out += "\\n"
                case 0x0D: out += "\\r"
                case 0x09: out += "\\t"
                default: out += (byte < 16 ? "\\x0" : "\\x") + String(byte, radix: 16)
                }
            }
            index += length
        }
        return out
    }

    // MARK: Key names

    /// How a key is shown and passed around. Redis keys are bytes: plain text stays as
    /// it is, anything else — and text that starts with a quote — is written the way
    /// the console would take it, so `keyBytes` can always tell which key was meant.
    public static func keyName(_ bytes: [UInt8]) -> String {
        guard let text = String(validating: bytes, as: UTF8.self), !text.hasPrefix("\""),
              !text.unicodeScalars.contains(where: needsEscape) else { return quoted(bytes) }
        return text
    }

    /// The key behind a `keyName`.
    public static func keyBytes(_ name: String) -> [UInt8] {
        guard name.hasPrefix("\""), let tokens = tokenizeBytes(name), tokens.count == 1 else { return Array(name.utf8) }
        return tokens[0]
    }

    /// The command the key named `key` (a `keyName`) opens with in a console tab — bounded reads
    /// for the collection types so a huge value can't flood the grid.
    public static func readCommand(key: String, type: String, limit: Int = 500) -> String {
        let quoted = key.hasPrefix("\"") ? key : quoteKey(key)
        switch type.lowercased() {
        case "string": return "GET \(quoted)"
        case "list": return "LRANGE \(quoted) 0 \(limit - 1)"
        case "hash": return "HGETALL \(quoted)"
        case "set": return "SMEMBERS \(quoted)"
        case "zset": return "ZRANGE \(quoted) 0 \(limit - 1) WITHSCORES"
        case "stream": return "XRANGE \(quoted) - + COUNT \(limit)"
        default: return "TYPE \(quoted)"
        }
    }
}

/// Renders Redis data into the grid's `QueryResult` shape — pure and tested,
/// like the SQL-side display helpers.
public enum RedisGridDisplay {
    /// The key browser's page: key / type / TTL / size / value-preview columns.
    public static func keyListResult(_ keys: [RedisKeyInfo], truncated: Bool) -> QueryResult {
        QueryResult(
            columns: [
                ColumnDescriptor(name: "key", typeName: "string"),
                ColumnDescriptor(name: "type", typeName: "string"),
                ColumnDescriptor(name: "ttl", typeName: "int"),
                ColumnDescriptor(name: "size", typeName: "int"),
                ColumnDescriptor(name: "value", typeName: "string"),
            ],
            rows: keys.map {
                [Cell($0.key), Cell($0.type), Cell($0.ttlSeconds.map(String.init)),
                 Cell($0.size.map(String.init)), Cell($0.preview)]
            },
            isTruncated: truncated,
            returnsRows: true)
    }

    /// The rows of a next page that aren't listed yet: SCAN may return a key twice.
    public static func newRows(_ rows: [[Cell]], after listed: [[Cell]]) -> [[Cell]] {
        var seen = Set(listed.compactMap { $0.first?.text })
        return rows.filter { $0.first?.text.map { seen.insert($0).inserted } ?? true }
    }
}
