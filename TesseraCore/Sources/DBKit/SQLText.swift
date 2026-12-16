import Foundation

/// Pure text helpers for the SQL editor and data-view filter, kept in the core so
/// they can be unit-tested (the AppKit editors that use them can't be).
public enum SQLText {
    /// True when the end of `prefix` sits inside an unclosed string literal. Used to
    /// suppress autocomplete inside values, so typing `'Li%'` isn't turned into `LIKE`.
    public static func isInsideStringLiteral(_ prefix: String, syntax: SQLSyntax) -> Bool {
        guard let last = SQLTokens(prefix, syntax: syntax).tokens.last else { return false }
        return last.kind == .string && !last.isClosed
    }

    /// True when `replacement` differs from `existing` only by letter case — the
    /// signature of automatic capitalization/autocorrect, which we reject so typed
    /// SQL isn't "corrected" (`li` → `Li`).
    public static func isCaseOnlyChange(from existing: String, to replacement: String) -> Bool {
        existing != replacement && existing.lowercased() == replacement.lowercased()
    }

    /// Candidates in `pool` that continue `partial` (case-insensitive prefix),
    /// excluding an exact match. Input order is preserved.
    public static func completions(for partial: String, in pool: [String]) -> [String] {
        let lower = partial.lowercased()
        guard !lower.isEmpty else { return [] }
        return pool.filter { $0.lowercased().hasPrefix(lower) && $0.lowercased() != lower }
    }

    /// Blanks comments and the contents of string literals, so pattern matching can't
    /// be fooled by text inside them. Every string delimiter reads as `'` in the copy,
    /// whatever the original used. The copy has as many `Character`s as the original,
    /// so indices into `Array(text)` carry over.
    public static func maskLiteralsAndComments(_ text: String, syntax: SQLSyntax) -> String {
        let tokens = SQLTokens(text, syntax: syntax).tokens
        var output: String = ""
        output.reserveCapacity(text.utf8.count)
        var next = 0
        var offset = 0
        for character in text {
            let position = offset
            offset += character.utf16.count
            while next < tokens.count, tokens[next].range.upperBound <= position { next += 1 }
            guard next < tokens.count, tokens[next].range.contains(position) else {
                output.append(character)
                continue
            }
            let token = tokens[next]
            let isDelimiter = position == token.range.lowerBound
                || (token.isClosed && position == token.range.upperBound - 1)
            switch token.kind {
            case .comment, .executableCommentMark, .delimiterCommand:
                output.append(" ")
            case .string:
                output.append(isDelimiter ? "'" : " ")
            default:
                output.append(character)
            }
        }
        return output
    }

    /// `maskLiteralsAndComments` for code that counts in UTF-16 offsets.
    static func maskedUTF16(_ text: String, syntax: SQLSyntax) -> String {
        let source = SQLTokens(text, syntax: syntax)
        var units = source.units
        for token in source.tokens where !token.isCode || token.kind == .string {
            guard token.kind != .terminator else { continue }
            for index in token.range { units[index] = 32 }
        }
        return String(decoding: units, as: UTF16.self)
    }

    private static let dml: Set<String> = ["INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE"]
    private static let mainVerbs = dml.union(["SELECT", "VALUES", "TABLE"])

    /// What a statement does: its first keyword, or for `WITH …` the verb the CTEs
    /// lead up to. Comments and opening parentheses are skipped.
    static func verb(of code: [SQLCodeToken]) -> String {
        guard let first = code.first(where: { !$0.isSymbol("(") }), first.kind == .word else { return "" }
        guard first.keyword == "WITH" else { return first.keyword }
        return code.first { $0.kind == .word && $0.depth == first.depth && mainVerbs.contains($0.keyword) }?
            .keyword ?? "WITH"
    }

    /// `RETURNING` on the statement itself, not on a CTE inside it.
    private static func hasReturning(_ code: [SQLCodeToken]) -> Bool {
        code.contains { $0.depth == 0 && $0.isWord("RETURNING") }
    }

    /// An `INSERT`/`UPDATE`/`DELETE` (no `RETURNING`): a data-modifying command whose
    /// only result is an affected-row count, not a row set. Lets a driver take the
    /// metadata path to report "N rows affected".
    public static func isDML(_ sql: String, syntax: SQLSyntax) -> Bool {
        let code = SQLTokens(sql, syntax: syntax).code()
        return dml.contains(verb(of: code)) && !hasReturning(code)
    }

    /// `sql` up to its last token of code, without a closing `;` or comment.
    public static func withoutTerminator(_ sql: String, syntax: SQLSyntax) -> String {
        let source = SQLTokens(sql, syntax: syntax)
        return source.code().last.map { source.text(0..<$0.range.upperBound) } ?? sql
    }

    /// Whether running `sql` can change what the schema tree shows.
    public static func changesSchema(_ sql: String, syntax: SQLSyntax) -> Bool {
        ["CREATE", "DROP", "ALTER", "RENAME"].contains(leadingKeyword(sql, syntax: syntax))
    }

    /// `text` with `statement` replaced, or nil when it isn't there exactly once — then
    /// there's no telling which occurrence is meant.
    public static func replacing(_ statement: String, with replacement: String, in text: String) -> String? {
        let parts = text.components(separatedBy: statement)
        return statement.isEmpty || parts.count != 2 ? nil : parts.joined(separator: replacement)
    }

    /// A statement whose verb returns rows: `SELECT`, `VALUES`, `TABLE`, also behind `WITH`.
    public static func isRead(_ sql: String, syntax: SQLSyntax) -> Bool {
        ["SELECT", "VALUES", "TABLE"].contains(verb(of: SQLTokens(sql, syntax: syntax).code()))
    }

    /// The first SQL keyword, skipping whitespace, comments and opening parentheses.
    public static func leadingKeyword(_ sql: String, syntax: SQLSyntax) -> String {
        let code = SQLTokens(sql, syntax: syntax).code()
        return code.first { !$0.isSymbol("(") }?.keyword ?? ""
    }

    /// The range (UTF-16) of the identifier word ending at `caret` — the run of
    /// letters/digits/underscore immediately before it. Length 0 when the caret isn't
    /// after such a character.
    public static func identifierRange(in text: String, caret: Int) -> NSRange {
        let ns = text as NSString
        let position = min(max(caret, 0), ns.length)
        var start = position
        while start > 0 {
            let character = ns.substring(with: NSRange(location: start - 1, length: 1)).first
            guard let character, character.isLetter || character.isNumber || character == "_" else { break }
            start -= 1
        }
        return NSRange(location: start, length: position - start)
    }
}
