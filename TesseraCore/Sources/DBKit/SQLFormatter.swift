import Foundation

/// Lays out SQL for reading: each clause on its own line, its contents indented
/// beneath it, subqueries nested, keywords in capitals.
///
/// Formatting only moves whitespace and changes the case of keywords — every token
/// comes out exactly as it went in, and the result is lexed again to prove it. When
/// that check fails, or the text holds something unfinished (an open string or
/// comment), `format` returns nil and the caller leaves the text alone.
///
/// Only queries and data changes (`SELECT`, `WITH`, `INSERT`, `UPDATE`, `DELETE`,
/// `VALUES`) are laid out. Any other statement — DDL, routine bodies, `DO` blocks,
/// session commands — is kept as written, because its shape is the author's.
public enum SQLFormatter {
    public struct Options: Sendable, Equatable {
        public var indent: String
        public var uppercaseKeywords: Bool

        public init(indent: String = "  ", uppercaseKeywords: Bool = true) {
            self.indent = indent
            self.uppercaseKeywords = uppercaseKeywords
        }
    }

    public static func format(_ sql: String, syntax: SQLSyntax,
                              options: Options = Options()) -> String? {
        let source = SQLTokens(sql, syntax: syntax)
        guard !source.tokens.isEmpty else { return nil }
        guard source.tokens.allSatisfy(\.isClosed) else { return nil }

        var chunks: [String] = []
        var current: [Int] = []
        func flush() {
            guard !current.isEmpty else { return }
            chunks.append(formatChunk(current, in: source, syntax: syntax, options: options))
            current = []
        }
        for (index, token) in source.tokens.enumerated() {
            if token.kind == .delimiterCommand {
                flush()
                chunks.append(source.text(token))
                continue
            }
            current.append(index)
            if token.kind == .terminator { flush() }
        }
        flush()

        var result = chunks.joined(separator: "\n\n")
        if let last = sql.unicodeScalars.last, CharacterSet.newlines.contains(last) {
            result += "\n"
        }
        return sameTokens(source, SQLTokens(result, syntax: syntax)) ? result : nil
    }

    // MARK: Statements

    /// One statement (with the comments before it and its terminator), laid out — or
    /// copied as written when it isn't a statement this formats.
    private static func formatChunk(_ indices: [Int], in source: SQLTokens, syntax: SQLSyntax,
                                    options: Options) -> String {
        let tokens = indices.map { source.tokens[$0] }
        let firstCode = tokens.first(where: { $0.isCode && $0.kind != .executableCommentMark })
        let formattable: Bool
        if let firstCode {
            if firstCode.kind == .word {
                formattable = statementStarters.contains(source.text(firstCode).uppercased())
            } else {
                formattable = firstCode.kind == .symbol && source.text(firstCode) == "("
            }
        } else {
            formattable = false
        }
        guard formattable else {
            let range = tokens.first!.range.lowerBound..<tokens.last!.range.upperBound
            return source.text(range)
        }
        var layout = Layout(source: source, tokens: tokens, options: options,
                            caseSensitiveNames: syntax.hashComments)
        return layout.run()
    }

    // MARK: Layout

    private struct Frame {
        /// Parentheses open around this frame's tokens.
        var parenDepth: Int
        /// Indent level of this frame's clause keywords.
        var level: Int
        /// Indent level of the line the opening parenthesis stood on.
        var openerLevel: Int
        var clause: String?
        var isSubquery: Bool
    }

    private struct Layout {
        let source: SQLTokens
        let tokens: [SQLToken]
        let options: Options

        var out = ""
        var atLineStart = true
        var lineLevel = 0
        var parenDepth = 0
        var frames = [Frame(parenDepth: 0, level: 0, openerLevel: 0, clause: nil, isSubquery: false)]
        /// The words that may still follow on the clause keyword's line
        /// (`GROUP` → `BY`); anything else drops to the clause's content line.
        var phrase: Set<String>?
        var contentPending = false
        var betweenDepth: Int?
        var caseDepth = 0
        /// The previous code token's keyword, for words that change meaning after it.
        var previousKeyword = ""
        var previousWasSymbol = false
        /// The previous code token was a name, so a word right after it may be an alias.
        var previousIsName = false
        /// MySQL: table names and aliases may be case-sensitive.
        let caseSensitiveNames: Bool
        var previous: SQLToken?

        init(source: SQLTokens, tokens: [SQLToken], options: Options, caseSensitiveNames: Bool) {
            self.caseSensitiveNames = caseSensitiveNames
            self.source = source
            self.tokens = tokens
            self.options = options
        }

        var frame: Frame {
            get { frames[frames.count - 1] }
            set { frames[frames.count - 1] = newValue }
        }

        var atFrameTop: Bool { parenDepth == frame.parenDepth }
        var contentLevel: Int { frame.level + 1 }

        mutating func run() -> String {
            for index in tokens.indices {
                handle(index)
            }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // MARK: Output

        mutating func newline(_ level: Int) {
            defer { atLineStart = true; lineLevel = level }
            guard !out.isEmpty else { return }
            if atLineStart, let lastNewline = out.lastIndex(of: "\n") {
                out.removeSubrange(out.index(after: lastNewline)...)
            } else {
                while out.last == " " { out.removeLast() }
                out += "\n"
            }
            out += String(repeating: options.indent, count: level)
        }

        mutating func emit(_ text: String, separator: String) {
            if !atLineStart { out += separator }
            out += text
            atLineStart = false
        }

        // MARK: Tokens

        mutating func handle(_ index: Int) {
            let token = tokens[index]
            let text = source.text(token)

            switch token.kind {
            case .comment:
                handleComment(token, at: index, text: text)
                return
            case .terminator:
                emit(text, separator: "")
                previous = token
                return
            default:
                break
            }

            // A qualified name (`t.order`) is a name, whatever it spells.
            let keyword = token.kind == .word && !isQualified(index) ? text.uppercased() : ""
            let next = nextCode(after: index)
            let nextKeyword = next.flatMap { $0.kind == .word ? source.text($0).uppercased() : nil }

            // Lines: decide where this token starts before deciding its spacing.
            var startedLine = false
            if token.kind == .word, atFrameTop {
                startedLine = placeWord(keyword, nextIsParen: next.map(isOpenParen) ?? false)
            }
            if token.kind == .symbol, text == ")", frames.count > 1, frame.isSubquery,
               parenDepth == frame.parenDepth {
                let opener = frame.openerLevel
                frames.removeLast()
                phrase = nil
                contentPending = false
                newline(opener)
                startedLine = true
            }
            // Adjacent string constants join only across a line break (PostgreSQL).
            if !startedLine, token.kind == .string, index > 0, tokens[index - 1].kind == .string,
               gapHasNewline(before: index) {
                newline(lineLevel)
                startedLine = true
            }
            if !startedLine, contentPending {
                if let phrase, token.kind == .word, phrase.contains(keyword) {
                    // Still the clause keyword's line.
                } else {
                    contentPending = false
                    phrase = nil
                    newline(contentLevel)
                }
            } else if startedLine {
                // `placeWord` set up the phrase for what follows.
            } else if token.kind == .word, let current = phrase, !current.contains(keyword) {
                phrase = nil
            }

            let rendered = render(token, text: text, keyword: keyword, nextKeyword: nextKeyword,
                                  at: index)
            emit(rendered, separator: separator(before: index))

            // Structure after the token.
            if token.kind == .symbol {
                switch text {
                case "(":
                    parenDepth += 1
                    if let nextKeyword, subqueryStarters.contains(nextKeyword) {
                        frames.append(Frame(parenDepth: parenDepth, level: lineLevel + 1,
                                            openerLevel: lineLevel, clause: nil, isSubquery: true))
                    }
                case ")":
                    parenDepth = max(0, parenDepth - 1)
                    if let depth = betweenDepth, depth > parenDepth { betweenDepth = nil }
                case ",":
                    if atFrameTop, let clause = frame.clause, !inlineClauses.contains(clause) {
                        newline(contentLevel)
                    }
                case ";":
                    // A statement inside a routine body, under a changed DELIMITER.
                    newline(frame.level)
                default:
                    break
                }
            }
            if token.kind == .word {
                if keyword == "BETWEEN" { betweenDepth = parenDepth }
                if keyword == "CASE" { caseDepth += 1 }
                if keyword == "END", caseDepth > 0 { caseDepth -= 1 }
            }
            if token.isCode, token.kind != .executableCommentMark {
                previousKeyword = keyword.isEmpty ? (token.kind == .symbol ? text : "") : keyword
                previousWasSymbol = token.kind == .symbol
                previousIsName = token.kind == .quotedIdentifier
                    || (token.kind == .word && !keywords.contains(keyword))
            }
            previous = token
        }

        /// Breaks the line for a clause, join or condition keyword at this frame's top.
        /// True when it started a new line.
        mutating func placeWord(_ keyword: String, nextIsParen: Bool) -> Bool {
            if let continuation = phrase, continuation.contains(keyword) { return false }

            if clauseStarters.contains(keyword), !noBreakAfter.contains(previousKeyword),
               !(keyword == "FROM" && ["DELETE", "DISTINCT"].contains(previousKeyword)) {
                // `WITH` opens a statement; elsewhere it's `WITH ROLLUP`, `WITH ORDINALITY`….
                if keyword == "WITH", !["", "("].contains(previousKeyword) { return false }
                // MySQL's `VALUES(col)` function, after `=` or `,`.
                if keyword == "VALUES", previousWasSymbol, previousKeyword != ")" { return false }
                frame.clause = keyword
                betweenDepth = nil
                newline(frame.level)
                phrase = clausePhrases[keyword] ?? []
                contentPending = !inlineClauses.contains(keyword)
                return true
            }

            if joinWords.contains(keyword), joinClauses.contains(frame.clause ?? ""),
               !(nextIsParen && ["LEFT", "RIGHT"].contains(keyword)),
               !joinWords.contains(previousKeyword) {
                newline(contentLevel)
                phrase = joinWords
                contentPending = false
                return true
            }

            if ["AND", "OR"].contains(keyword) {
                if keyword == "AND", betweenDepth == parenDepth {
                    betweenDepth = nil
                    return false
                }
                switch frame.clause {
                case "WHERE", "HAVING":
                    newline(contentLevel)
                    return true
                case "FROM", "UPDATE", "DELETE":
                    newline(contentLevel + 1)
                    return true
                default:
                    return false
                }
            }
            return false
        }

        mutating func handleComment(_ token: SQLToken, at index: Int, text: String) {
            let ownLine = previous == nil || gapHasNewline(before: index)
            if ownLine {
                let level = contentPending ? contentLevel : lineLevel
                if !out.isEmpty { newline(level) }
            }
            emit(text, separator: " ")
            let isLineComment = !text.hasPrefix("/*")
            if isLineComment || ownLine {
                newline(contentPending ? contentLevel : lineLevel)
            }
            previous = token
        }

        // MARK: Spacing

        func separator(before index: Int) -> String {
            guard index > 0 else { return "" }
            let token = tokens[index]
            let prior = tokens[index - 1]
            let text = source.text(token)
            let priorText = source.text(prior)
            let adjacent = prior.range.upperBound == token.range.lowerBound

            if prior.kind == .comment { return " " }
            if prior.kind == .executableCommentMark || token.kind == .executableCommentMark {
                return adjacent ? "" : " "
            }
            if token.kind == .symbol, [",", ")", ";"].contains(text) { return "" }
            if prior.kind == .symbol, priorText == "(" { return "" }
            if text == "." || priorText == "." { return "" }

            if token.kind == .symbol, text == "(" {
                if prior.kind == .word, spacedBeforeParen.contains(priorText.uppercased()),
                   !(priorText.uppercased() == "VALUES" && isFunctionValues(at: index - 1)) {
                    return " "
                }
                return adjacent ? "" : " "
            }

            // A prefix glued to a literal: `E'…'`, `N'…'`, `X'…'`, `_utf8'…'`.
            if prior.kind == .word, token.kind == .string || token.kind == .quotedIdentifier {
                return adjacent ? "" : " "
            }

            let tokenIsOperator = isOperatorSymbol(token)
            let priorIsOperator = isOperatorSymbol(prior)
            if tokenIsOperator, priorIsOperator, adjacent { return "" }
            if tokenIsOperator {
                let run = operatorRun(startingAt: index)
                return isSpacedBinary(run, at: index) ? " " : (adjacent ? "" : " ")
            }
            if priorIsOperator {
                let start = operatorRunStart(endingAt: index - 1)
                let run = operatorRun(startingAt: start)
                return isSpacedBinary(run, at: start) ? " " : (adjacent ? "" : " ")
            }
            return " "
        }

        /// MySQL's `VALUES(col)` function: `VALUES` after an operator or a comma.
        func isFunctionValues(at index: Int) -> Bool {
            guard let before = tokens[..<index].last(where: { $0.isCode }) else { return false }
            return before.kind == .symbol && source.text(before) != ")"
        }

        func isOperatorSymbol(_ token: SQLToken) -> Bool {
            guard token.kind == .symbol else { return false }
            return !["(", ")", ",", ".", ";"].contains(source.text(token))
        }

        /// The operator spelled by the symbols written together from `index`.
        func operatorRun(startingAt index: Int) -> String {
            var text = source.text(tokens[index])
            var i = index + 1
            while i < tokens.count, isOperatorSymbol(tokens[i]),
                  tokens[i - 1].range.upperBound == tokens[i].range.lowerBound {
                text += source.text(tokens[i])
                i += 1
            }
            return text
        }

        func operatorRunStart(endingAt index: Int) -> Int {
            var i = index
            while i > 0, isOperatorSymbol(tokens[i - 1]),
                  tokens[i - 1].range.upperBound == tokens[i].range.lowerBound {
                i -= 1
            }
            return i
        }

        /// A known binary operator with a value on its left gets a space each side;
        /// anything else (`::`, `$1`, `@var`, a sign) keeps its spacing as written.
        func isSpacedBinary(_ run: String, at index: Int) -> Bool {
            guard spacedOperators.contains(run), index > 0 else { return false }
            var i = index - 1
            while i >= 0, tokens[i].kind == .comment { i -= 1 }
            guard i >= 0 else { return false }
            let prior = tokens[i]
            switch prior.kind {
            case .number, .string, .quotedIdentifier:
                return true
            case .word:
                let word = source.text(prior).uppercased()
                return !keywords.contains(word) || ["NULL", "TRUE", "FALSE", "END"].contains(word)
            case .symbol:
                let text = source.text(prior)
                return text == ")" || (text == "*" && i > 0 && source.text(tokens[i - 1]) == ".")
            default:
                return false
            }
        }

        // MARK: Words

        func render(_ token: SQLToken, text: String, keyword: String, nextKeyword: String?,
                    at index: Int) -> String {
            guard options.uppercaseKeywords, token.kind == .word, keywords.contains(keyword),
                  text != keyword else { return text }
            // A name in a table's place is a name, even one spelled like a keyword.
            if tableNamePosition.contains(previousKeyword) { return text }
            if keyword == "END", caseDepth == 0 { return text }
            if caseSensitiveNames, softKeywords.contains(keyword), previousIsName { return text }
            return keyword
        }

        func isQualified(_ index: Int) -> Bool {
            (index > 0 && source.text(tokens[index - 1]) == ".")
                || (index + 1 < tokens.count && source.text(tokens[index + 1]) == ".")
        }

        func nextCode(after index: Int) -> SQLToken? {
            tokens[(index + 1)...].first { $0.isCode && $0.kind != .executableCommentMark }
        }

        func isOpenParen(_ token: SQLToken) -> Bool {
            token.kind == .symbol && source.text(token) == "("
        }

        func gapHasNewline(before index: Int) -> Bool {
            let start = index > 0 ? tokens[index - 1].range.upperBound : tokens[index].range.lowerBound
            let end = tokens[index].range.lowerBound
            guard start < end else { return false }
            return source.units[start..<end].contains { $0 == 10 || $0 == 13 }
        }
    }

    // MARK: Verification

    /// The same tokens in the same order: only whitespace and keyword case differ.
    static func sameTokens(_ a: SQLTokens, _ b: SQLTokens) -> Bool {
        guard a.tokens.count == b.tokens.count else { return false }
        for (x, y) in zip(a.tokens, b.tokens) {
            guard x.kind == y.kind, x.isClosed == y.isClosed else { return false }
            let left = a.text(x), right = b.text(y)
            if left == right { continue }
            guard x.kind == .word, left.uppercased() == right.uppercased() else { return false }
        }
        return true
    }

    // MARK: Vocabulary

    private static let statementStarters: Set<String> = [
        "SELECT", "WITH", "INSERT", "UPDATE", "DELETE", "VALUES",
    ]

    private static let subqueryStarters: Set<String> = ["SELECT", "WITH", "VALUES"]

    private static let clauseStarters: Set<String> = [
        "SELECT", "FROM", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET",
        "UNION", "INTERSECT", "EXCEPT", "VALUES", "SET", "RETURNING", "INSERT",
        "UPDATE", "DELETE", "WITH", "WINDOW",
    ]

    /// Words that may follow a clause keyword on its own line.
    private static let clausePhrases: [String: Set<String>] = [
        "GROUP": ["BY"], "ORDER": ["BY"],
        "INSERT": ["INTO", "IGNORE"], "DELETE": ["FROM"],
        "UNION": ["ALL", "DISTINCT"], "INTERSECT": ["ALL", "DISTINCT"],
        "EXCEPT": ["ALL", "DISTINCT"], "SELECT": ["DISTINCT", "ALL"],
        "WITH": ["RECURSIVE"],
    ]

    /// Clauses whose contents stay on the keyword's line, commas included.
    private static let inlineClauses: Set<String> = ["LIMIT", "OFFSET"]

    /// After these, a clause keyword is part of another construct: `FOR UPDATE`,
    /// `ON UPDATE CASCADE`, `DO UPDATE SET`, `ON DUPLICATE KEY UPDATE`, `WITHIN GROUP`.
    private static let noBreakAfter: Set<String> = [
        "FOR", "ON", "DO", "KEY", "WITHIN", "NO", "CHARACTER",
    ]

    private static let joinWords: Set<String> = [
        "JOIN", "INNER", "LEFT", "RIGHT", "FULL", "OUTER", "CROSS", "NATURAL", "STRAIGHT_JOIN",
    ]

    private static let joinClauses: Set<String> = ["FROM", "UPDATE", "DELETE"]

    /// Keywords written apart from a parenthesis that follows them; other words keep
    /// the spacing they had (`count(*)` stays glued — MySQL reads `count (*)` as a name).
    private static let spacedBeforeParen: Set<String> = [
        "IN", "VALUES", "AS", "EXISTS", "ON", "USING", "OVER", "FROM", "JOIN", "AND", "OR",
        "NOT", "WHERE", "SELECT", "WHEN", "THEN", "ELSE", "RETURNING", "ANY", "ALL", "SOME",
        "HAVING", "BY", "SET", "UNION", "INTERSECT", "EXCEPT", "LATERAL",
    ]

    private static let spacedOperators: Set<String> = [
        "=", "<>", "!=", "<", ">", "<=", ">=", "+", "-", "*", "/", "%", "||", "->", "->>", ":=",
    ]

    /// After these the next word is a table name: left in the case it was written in,
    /// since MySQL table names can be case-sensitive.
    private static let tableNamePosition: Set<String> = [
        "FROM", "JOIN", "INTO", "UPDATE", "TABLE",
    ]

    /// Words put in capitals anywhere. All are reserved in MySQL — the one engine where
    /// a name's case can matter — so none can be an unquoted name there.
    private static let reservedKeywords: Set<String> = [
        "SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS", "IN", "AS", "ON",
        "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "CROSS", "NATURAL", "GROUP", "BY",
        "ORDER", "HAVING", "LIMIT", "UNION", "ALL", "DISTINCT", "INSERT", "INTO",
        "VALUES", "UPDATE", "SET", "DELETE", "CASE", "WHEN", "THEN", "ELSE", "WITH",
        "RECURSIVE", "BETWEEN", "LIKE", "EXISTS", "DESC", "ASC", "DEFAULT", "USING",
        "INTERVAL", "EXCEPT", "INTERSECT", "TRUE", "FALSE", "OVER", "PARTITION", "WINDOW",
        "IGNORE", "KEY", "FOR", "LATERAL", "STRAIGHT_JOIN", "REGEXP", "COLLATE",
    ]

    /// Keywords that can also be names (`END`, `last`, `offset`). Capitalised too, except
    /// where MySQL could read them as a case-sensitive alias — right after a name.
    private static let softKeywords: Set<String> = [
        "END", "OFFSET", "RETURNING", "ILIKE", "FULL", "DUPLICATE", "CONFLICT", "DO",
        "NOTHING", "ANY", "SOME", "CAST", "ESCAPE", "NULLS", "FIRST", "LAST", "ROLLUP",
    ]

    private static let keywords = reservedKeywords.union(softKeywords)
}
