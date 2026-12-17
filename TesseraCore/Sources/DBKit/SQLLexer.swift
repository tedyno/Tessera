import Foundation

/// How one engine spells strings, quoted names and comments. Every scan of SQL text
/// goes through `SQLLexer` with one of these: the engines disagree on where a literal
/// ends (`'\'`), and guessing wrong turns text into code or code into text.
public struct SQLSyntax: Sendable, Equatable {
    /// `\'` inside a plain string is an escaped quote (MySQL, MariaDB).
    public var backslashEscapes = false
    /// `"…"` is a string, not an identifier (MySQL, MariaDB without `ANSI_QUOTES`).
    public var doubleQuotesAreStrings = false
    /// `E'…'` strings, whose backslashes always escape (PostgreSQL).
    public var escapeStringPrefix = false
    /// `$$…$$` and `$tag$…$tag$` (PostgreSQL).
    public var dollarQuotes = false
    public var backtickIdentifiers = false
    /// `[name]` (SQLite).
    public var bracketIdentifiers = false
    public var hashComments = false
    /// `/* /* */ */` is one comment (PostgreSQL).
    public var nestedComments = false
    /// `--` only starts a comment before whitespace, so `1--1` is arithmetic (MySQL).
    public var dashCommentNeedsSpace = false
    /// A lone `\r` ends a `--` comment (PostgreSQL).
    public var carriageReturnEndsComment = false
    /// `/*! … */` is executed (MySQL, MariaDB).
    public var executableComments = false
    /// `/*M! … */` is executed as well (MariaDB).
    public var mariaDBExecutableComments = false
    /// `DELIMITER //` lines change the statement terminator (the mysql client's
    /// convention, which every routine script relies on).
    public var delimiterCommand = false

    public init() {}

    public static let postgres: SQLSyntax = {
        var syntax = SQLSyntax()
        syntax.escapeStringPrefix = true
        syntax.dollarQuotes = true
        syntax.nestedComments = true
        syntax.carriageReturnEndsComment = true
        return syntax
    }()

    public static let mysql: SQLSyntax = {
        var syntax = SQLSyntax()
        syntax.backslashEscapes = true
        syntax.doubleQuotesAreStrings = true
        syntax.backtickIdentifiers = true
        syntax.hashComments = true
        syntax.dashCommentNeedsSpace = true
        syntax.executableComments = true
        syntax.delimiterCommand = true
        return syntax
    }()

    public static let mariadb: SQLSyntax = {
        var syntax = SQLSyntax.mysql
        syntax.mariaDBExecutableComments = true
        return syntax
    }()

    public static let sqlite: SQLSyntax = {
        var syntax = SQLSyntax()
        syntax.backtickIdentifiers = true
        syntax.bracketIdentifiers = true
        return syntax
    }()

    /// This syntax plus every other way a server setting could make the same engine
    /// read the text (`NO_BACKSLASH_ESCAPES`, `ANSI_QUOTES`,
    /// `standard_conforming_strings`). A check that must not be fooled has to hold
    /// for all of them.
    var variants: [SQLSyntax] {
        var result = [self]
        func add(_ change: (inout SQLSyntax) -> Void) {
            var variant = self
            change(&variant)
            if !result.contains(variant) { result.append(variant) }
        }
        if executableComments {
            for backslash in [true, false] {
                for quotes in [true, false] {
                    add { $0.backslashEscapes = backslash; $0.doubleQuotesAreStrings = quotes }
                }
            }
        }
        if escapeStringPrefix {
            add { $0.backslashEscapes = true }
        }
        return result
    }
}

struct SQLToken: Equatable {
    enum Kind: Equatable {
        case word
        case number
        case string
        case quotedIdentifier
        case comment
        /// The `/*!50000` or `*/` around executed comment text; the text between them
        /// is lexed as ordinary code.
        case executableCommentMark
        case symbol
        /// `;`, or whatever `DELIMITER` made it.
        case terminator
        /// A whole `DELIMITER …` line, which the client consumes.
        case delimiterCommand
    }

    var kind: Kind
    /// UTF-16 offsets — what the editor counts in.
    var range: Range<Int>
    /// False for a string, name or comment that runs to the end of the text.
    var isClosed = true

    /// Part of the statement the server executes, as opposed to a comment.
    var isCode: Bool {
        switch kind {
        case .comment, .executableCommentMark, .terminator, .delimiterCommand: false
        default: true
        }
    }
}

/// SQL text with its tokens. Works on UTF-16 units: all SQL punctuation is ASCII, and
/// walking `Character`s would fuse `\r\n` — or a quote and a combining accent — into
/// something that equals neither.
struct SQLTokens {
    let units: [UInt16]
    let tokens: [SQLToken]

    init(_ sql: String, syntax: SQLSyntax) {
        units = Array(sql.utf16)
        tokens = SQLLexer.tokens(in: units, syntax: syntax)
    }

    func text(_ range: Range<Int>) -> String {
        String(decoding: units[range], as: UTF16.self)
    }

    func text(_ token: SQLToken) -> String { text(token.range) }
}

/// A token of the executed code with what callers compare it by.
struct SQLCodeToken {
    var kind: SQLToken.Kind
    var range: Range<Int>
    /// Uppercased for an unquoted word, the symbol itself for a symbol, else empty.
    var keyword: String
    /// The name a word or quoted identifier stands for, unquoted.
    var name: String?
    /// Parentheses around this token; a parenthesis has the depth outside it.
    var depth: Int

    func isSymbol(_ symbol: String) -> Bool { kind == .symbol && keyword == symbol }
    func isWord(_ words: String...) -> Bool { kind == .word && words.contains(keyword) }
}

extension SQLTokens {
    /// The code tokens within `range` (all of them by default), comments dropped.
    func code(in range: Range<Int>? = nil) -> [SQLCodeToken] {
        var result: [SQLCodeToken] = []
        var depth = 0
        for token in tokens where token.isCode {
            if let range, token.range.lowerBound < range.lowerBound
                || token.range.upperBound > range.upperBound { continue }
            var code = SQLCodeToken(kind: token.kind, range: token.range, keyword: "",
                                    name: nil, depth: depth)
            switch token.kind {
            case .word:
                let word = text(token)
                code.keyword = word.uppercased()
                code.name = word
            case .symbol:
                code.keyword = text(token)
                if code.keyword == "(" { depth += 1 }
                if code.keyword == ")" { depth = max(0, depth - 1); code.depth = depth }
            case .quotedIdentifier:
                code.name = unquoted(token)
            default:
                break
            }
            result.append(code)
        }
        return result
    }

    /// What a `$$…$$` string holds, without its tags. Nil for any other token.
    func dollarQuotedBody(_ range: Range<Int>) -> Range<Int>? {
        let dollar = UInt16(ascii: "$")
        guard units[range].first == dollar,
              let tagEnd = units[range].dropFirst().firstIndex(of: dollar) else { return nil }
        let tag = units[range.lowerBound...tagEnd]
        let isClosed = range.count >= 2 * tag.count && units[range].suffix(tag.count).elementsEqual(tag)
        return tag.endIndex..<(isClosed ? range.upperBound - tag.count : range.upperBound)
    }

    /// The identifier a quoted token names, its doubled quotes collapsed.
    private func unquoted(_ token: SQLToken) -> String {
        guard let open = units[token.range].first else { return "" }
        let end = token.isClosed ? token.range.upperBound - 1 : token.range.upperBound
        let start = min(token.range.lowerBound + 1, end)
        let body = text(start..<end)
        guard open != UInt16(ascii: "[") else { return body }
        let quote = String(decoding: [open], as: UTF16.self)
        return body.replacingOccurrences(of: quote + quote, with: quote)
    }
}

private extension UInt16 {
    init(ascii scalar: Unicode.Scalar) { self = UInt16(UInt8(ascii: scalar)) }
}

enum SQLLexer {
    static func tokens(in units: [UInt16], syntax: SQLSyntax) -> [SQLToken] {
        var lexer = Scanner(units: units, syntax: syntax)
        return lexer.run()
    }

    static func isDigit(_ unit: UInt16) -> Bool { unit >= 48 && unit <= 57 }

    static func isWordStart(_ unit: UInt16) -> Bool {
        (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || unit == 95 || unit >= 128
    }

    static func isWordPart(_ unit: UInt16) -> Bool {
        isWordStart(unit) || isDigit(unit) || unit == 36   // $
    }

    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 32 || (unit >= 9 && unit <= 13)
    }

    private struct Scanner {
        let units: [UInt16]
        let syntax: SQLSyntax
        var position = 0
        var tokens: [SQLToken] = []
        var delimiter: [UInt16] = [UInt16(ascii: ";")]
        var insideExecutableComment = false
        /// No code since the last terminator — where a `DELIMITER` line is allowed.
        var atStatementStart = true

        private static let quote = UInt16(ascii: "'")
        private static let doubleQuote = UInt16(ascii: "\"")
        private static let backtick = UInt16(ascii: "`")
        private static let backslash = UInt16(ascii: "\\")
        private static let dash = UInt16(ascii: "-")
        private static let slash = UInt16(ascii: "/")
        private static let star = UInt16(ascii: "*")
        private static let dollar = UInt16(ascii: "$")
        private static let newline = UInt16(ascii: "\n")
        private static let carriageReturn = UInt16(ascii: "\r")

        init(units: [UInt16], syntax: SQLSyntax) {
            self.units = units
            self.syntax = syntax
        }

        private func unit(_ offset: Int = 0) -> UInt16? {
            let index = position + offset
            return index < units.count ? units[index] : nil
        }

        private mutating func emit(_ kind: SQLToken.Kind, from start: Int, closed: Bool = true) {
            let token = SQLToken(kind: kind, range: start..<position, isClosed: closed)
            tokens.append(token)
            if token.isCode { atStatementStart = false }
            if kind == .terminator { atStatementStart = true }
        }

        private func hasDelimiter(at index: Int) -> Bool {
            guard index + delimiter.count <= units.count else { return false }
            for offset in delimiter.indices where units[index + offset] != delimiter[offset] {
                return false
            }
            return true
        }

        mutating func run() -> [SQLToken] {
            while let c = unit() {
                let start = position
                if SQLLexer.isSpace(c) { position += 1; continue }
                if hasDelimiter(at: position) {
                    position += delimiter.count
                    emit(.terminator, from: start)
                    continue
                }
                if scanComment(c) { continue }
                if c == Self.quote {
                    scanQuoted(by: c, kind: .string, backslash: syntax.backslashEscapes)
                } else if c == Self.doubleQuote {
                    let isString = syntax.doubleQuotesAreStrings
                    scanQuoted(by: c, kind: isString ? .string : .quotedIdentifier,
                               backslash: isString && syntax.backslashEscapes)
                } else if c == Self.backtick, syntax.backtickIdentifiers {
                    scanQuoted(by: c, kind: .quotedIdentifier, backslash: false)
                } else if c == UInt16(ascii: "["), syntax.bracketIdentifiers {
                    scanBracketed()
                } else if c == Self.dollar, syntax.dollarQuotes, let tag = dollarTag() {
                    scanDollarQuoted(tag)
                } else if SQLLexer.isDigit(c) {
                    scanNumber()
                } else if SQLLexer.isWordStart(c) {
                    scanWord()
                } else {
                    position += 1
                    emit(.symbol, from: start)
                }
            }
            return tokens
        }

        // MARK: Comments

        private mutating func scanComment(_ c: UInt16) -> Bool {
            let start = position
            if c == Self.dash, unit(1) == Self.dash {
                let next = unit(2)
                if !syntax.dashCommentNeedsSpace || next.map({ $0 <= 32 }) ?? true {
                    scanLineComment()
                    return true
                }
            }
            if c == UInt16(ascii: "#"), syntax.hashComments {
                scanLineComment()
                return true
            }
            if c == Self.star, unit(1) == Self.slash, insideExecutableComment {
                position += 2
                insideExecutableComment = false
                emit(.executableCommentMark, from: start)
                return true
            }
            guard c == Self.slash, unit(1) == Self.star else { return false }
            if let length = executableCommentOpener() {
                position += length
                insideExecutableComment = true
                emit(.executableCommentMark, from: start)
                return true
            }
            position += 2
            var depth = 1
            while position < units.count, depth > 0 {
                if unit() == Self.star, unit(1) == Self.slash {
                    depth -= 1
                    position += 2
                } else if syntax.nestedComments, unit() == Self.slash, unit(1) == Self.star {
                    depth += 1
                    position += 2
                } else {
                    position += 1
                }
            }
            emit(.comment, from: start, closed: depth == 0)
            return true
        }

        /// The line break is left out, so a masked copy keeps its lines.
        private mutating func scanLineComment() {
            let start = position
            while let c = unit(), c != Self.newline,
                  !(syntax.carriageReturnEndsComment && c == Self.carriageReturn) {
                position += 1
            }
            emit(.comment, from: start)
        }

        /// Length of `/*!`, `/*!50701` or `/*M!100100` at the current position.
        private func executableCommentOpener() -> Int? {
            let bang = UInt16(ascii: "!")
            var length: Int
            if syntax.executableComments, unit(2) == bang {
                length = 3
            } else if syntax.mariaDBExecutableComments, unit(2) == UInt16(ascii: "M"),
                      unit(3) == bang {
                length = 4
            } else {
                return nil
            }
            let digits = length
            while length < digits + 6, let c = unit(length), SQLLexer.isDigit(c) { length += 1 }
            return length
        }

        // MARK: Quoted text

        private mutating func scanQuoted(by quote: UInt16, kind: SQLToken.Kind, backslash: Bool) {
            let start = position
            position += 1
            while let c = unit() {
                if backslash, c == Self.backslash {
                    position = min(position + 2, units.count)
                } else if c == quote {
                    if unit(1) == quote { position += 2; continue }   // doubled = escaped
                    position += 1
                    emit(kind, from: start)
                    return
                } else {
                    position += 1
                }
            }
            emit(kind, from: start, closed: false)
        }

        private mutating func scanBracketed() {
            let start = position
            while let c = unit() {
                position += 1
                if c == UInt16(ascii: "]") { emit(.quotedIdentifier, from: start); return }
            }
            emit(.quotedIdentifier, from: start, closed: false)
        }

        /// `$$` or `$tag$` at the current position. `$1` is a parameter, not a tag.
        private func dollarTag() -> [UInt16]? {
            var index = position + 1
            while index < units.count, units[index] != Self.dollar {
                let c = units[index]
                guard SQLLexer.isWordStart(c)
                    || (index > position + 1 && SQLLexer.isDigit(c)) else { return nil }
                index += 1
            }
            guard index < units.count else { return nil }
            return Array(units[position...index])
        }

        private mutating func scanDollarQuoted(_ tag: [UInt16]) {
            let start = position
            position += tag.count
            while position + tag.count <= units.count {
                if units[position] == Self.dollar,
                   units[position..<position + tag.count].elementsEqual(tag) {
                    position += tag.count
                    emit(.string, from: start)
                    return
                }
                position += 1
            }
            position = units.count
            emit(.string, from: start, closed: false)
        }

        // MARK: Words and numbers

        /// Stops where the number does: servers read `1.5INTO` as two tokens, so a
        /// keyword glued to a number has to surface as a word here too.
        private mutating func scanNumber() {
            let start = position
            if unit() == 48, let x = unit(1), x | 32 == UInt16(ascii: "x"),
               let first = unit(2), Self.isHexDigit(first) {
                position += 2
                while let c = unit(), Self.isHexDigit(c) { position += 1 }
                emit(.number, from: start)
                return
            }
            skipDigits()
            if unit() == UInt16(ascii: "."), let next = unit(1), SQLLexer.isDigit(next) {
                position += 1
                skipDigits()
            }
            if let e = unit(), e | 32 == UInt16(ascii: "e") {
                let hasSign = unit(1) == UInt16(ascii: "+") || unit(1) == Self.dash
                if let digit = unit(hasSign ? 2 : 1), SQLLexer.isDigit(digit) {
                    position += hasSign ? 2 : 1
                    skipDigits()
                }
            }
            emit(.number, from: start)
        }

        private mutating func skipDigits() {
            while let c = unit(), SQLLexer.isDigit(c) { position += 1 }
        }

        private static func isHexDigit(_ unit: UInt16) -> Bool {
            SQLLexer.isDigit(unit) || (unit | 32 >= 97 && unit | 32 <= 102)
        }

        private mutating func scanWord() {
            let start = position
            // `END$$` with `$$` as the delimiter: the delimiter wins over the name.
            while let c = unit(), SQLLexer.isWordPart(c), !hasDelimiter(at: position) {
                position += 1
            }
            if atStatementStart, syntax.delimiterCommand, isDelimiterWord(start..<position) {
                scanDelimiterCommand(from: start)
                return
            }
            emit(.word, from: start)
            if syntax.escapeStringPrefix, position - start == 1,
               units[start] | 32 == UInt16(ascii: "e"), unit() == Self.quote {
                scanQuoted(by: Self.quote, kind: .string, backslash: true)
            }
        }

        private func isDelimiterWord(_ range: Range<Int>) -> Bool {
            guard range.count == 9,
                  String(decoding: units[range], as: UTF16.self).uppercased() == "DELIMITER"
            else { return false }
            return range.upperBound < units.count
                && (units[range.upperBound] == 32 || units[range.upperBound] == 9)
        }

        private mutating func scanDelimiterCommand(from start: Int) {
            while let c = unit(), c != Self.newline { position += 1 }
            let argument = units[(start + 9)..<position]
                .drop(while: SQLLexer.isSpace).prefix(while: { !SQLLexer.isSpace($0) })
            if !argument.isEmpty { delimiter = Array(argument) }
            emit(.delimiterCommand, from: start)
        }
    }
}
