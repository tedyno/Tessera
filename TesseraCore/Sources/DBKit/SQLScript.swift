import Foundation

/// Splits a `.sql` script into individual statements for sequential execution. What
/// counts as a boundary is `SQLStatements`' decision; fragments with nothing to
/// execute (blank lines, comments) are dropped, since MySQL rejects an empty query.
public enum SQLScript {
    public static func statements(in sql: String, syntax: SQLSyntax) -> [String] {
        let source = SQLTokens(sql, syntax: syntax)
        return SQLStatements.split(source).filter(\.hasCode).map {
            source.text($0.range).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}
