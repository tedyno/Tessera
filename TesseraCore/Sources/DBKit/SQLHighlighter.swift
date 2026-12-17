import Foundation

/// What the editor colours, read by the same lexer that splits and runs the text — so an
/// apostrophe in a comment or a `--` in a string can't throw the colours off.
public enum SQLHighlighter {
    public enum Kind: Sendable {
        case keyword, string, number, comment
    }

    public struct Span: Equatable, Sendable {
        public let range: NSRange
        public let kind: Kind
    }

    /// Up to this many UTF-16 units the text is read from its beginning; past it, only
    /// from the start of the requested range, to keep typing fast. A string or comment
    /// opened further up is then not recognised.
    static let fullScanLimit = 500_000

    /// The spans touching `range`, in order.
    public static func spans(of text: String, in range: NSRange, syntax: SQLSyntax) -> [Span] {
        let string = text as NSString
        let end = min(max(range.upperBound, 0), string.length)
        let start = end <= fullScanLimit ? 0 : min(max(range.location, 0), end)
        guard end > start else { return [] }
        // Everything up to the end of the range decides what the range contains; what
        // follows it doesn't.
        let sql = string.substring(with: NSRange(location: start, length: end - start))
        return spans(of: SQLTokens(sql, syntax: syntax), at: start, from: range.location,
                     syntax: syntax, isRoutineBody: false)
    }

    /// The spans of `source`, which begins at `offset` of the edited text, that reach past
    /// `location`. The body of a DO block or of a function is a string to the server but
    /// code to whoever writes it, so its insides are coloured as such.
    private static func spans(of source: SQLTokens, at offset: Int, from location: Int,
                              syntax: SQLSyntax, isRoutineBody: Bool) -> [Span] {
        var result: [Span] = []
        func add(_ range: Range<Int>, _ kind: Kind) {
            guard offset + range.upperBound > location else { return }
            result.append(Span(range: NSRange(location: offset + range.lowerBound, length: range.count), kind: kind))
        }
        /// The words that open the statement: enough for `CREATE OR REPLACE FUNCTION`.
        var opening: [String] = []
        var previous = ""
        for token in source.tokens {
            let word = token.kind == .word ? source.text(token).uppercased() : ""
            if token.kind == .terminator {
                opening = []
            } else if token.isCode, opening.count < 4 {
                opening.append(word)
            }
            let isBlock = opening.first == "DO"
            let isRoutine = opening.first == "CREATE"
                && (opening.contains("FUNCTION") || opening.contains("PROCEDURE"))
            switch token.kind {
            case .word where keywords.contains(word)
                || (isRoutineBody || isBlock || isRoutine) && routineKeywords.contains(word):
                add(token.range, .keyword)
            case .delimiterCommand: add(token.range, .keyword)
            case .string:
                guard isBlock || isRoutine && previous == "AS",
                      let body = source.dollarQuotedBody(token.range) else {
                    add(token.range, .string)
                    break
                }
                add(token.range.lowerBound..<body.lowerBound, .string)
                if offset + body.upperBound > location {
                    result += spans(of: SQLTokens(source.text(body), syntax: syntax),
                                    at: offset + body.lowerBound, from: location,
                                    syntax: syntax, isRoutineBody: true)
                }
                if body.upperBound < token.range.upperBound {
                    add(body.upperBound..<token.range.upperBound, .string)
                }
            case .number: add(token.range, .number)
            case .comment, .executableCommentMark: add(token.range, .comment)
            default: break
            }
            if token.isCode { previous = word }
        }
        return result
    }

    private static let keywords: Set<String> = [
        "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "FULL", "INNER", "OUTER",
        "CROSS", "ON", "USING", "GROUP", "BY", "ORDER", "LIMIT", "OFFSET", "INSERT",
        "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "VIEW", "INDEX",
        "DROP", "ALTER", "ADD", "COLUMN", "AND", "OR", "NOT", "NULL", "AS", "DISTINCT",
        "IN", "LIKE", "ILIKE", "BETWEEN", "IS", "ASC", "DESC", "HAVING", "UNION", "ALL",
        "CASE", "WHEN", "THEN", "ELSE", "END", "WITH", "RETURNING", "PRIMARY", "KEY",
        "FOREIGN", "REFERENCES", "DEFAULT", "TRUE", "FALSE", "COUNT", "SUM", "AVG",
        "MIN", "MAX", "COALESCE", "CAST",
        "BEGIN", "START", "TRANSACTION", "COMMIT", "ROLLBACK", "SAVEPOINT", "TRUNCATE",
        "EXISTS", "EXPLAIN", "ANALYZE", "INTERVAL", "REPLACE",
    ]

    /// Keywords only where a routine is written; elsewhere they are likely column names.
    private static let routineKeywords: Set<String> = [
        "DO", "FUNCTION", "PROCEDURE", "RETURNS", "LANGUAGE", "DECLARE", "IF", "ELSIF",
        "ELSEIF", "LOOP", "WHILE", "FOR", "FOREACH", "EXIT", "CONTINUE", "RETURN", "QUERY",
        "EXECUTE", "PERFORM", "CALL", "RAISE", "EXCEPTION", "NOTICE", "WARNING", "STRICT",
    ]
}
