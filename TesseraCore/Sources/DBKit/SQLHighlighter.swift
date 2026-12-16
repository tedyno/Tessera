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
        let tokens = SQLTokens(string.substring(with: NSRange(location: start, length: end - start)), syntax: syntax)
        return tokens.tokens.compactMap { token in
            guard start + token.range.upperBound > range.location else { return nil }
            let kind: Kind
            switch token.kind {
            case .word where keywords.contains(tokens.text(token).uppercased()): kind = .keyword
            case .delimiterCommand: kind = .keyword
            case .string: kind = .string
            case .number: kind = .number
            case .comment, .executableCommentMark: kind = .comment
            default: return nil
            }
            return Span(range: NSRange(location: start + token.range.lowerBound, length: token.range.count), kind: kind)
        }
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
        "EXISTS", "EXPLAIN", "ANALYZE", "INTERVAL",
    ]
}
