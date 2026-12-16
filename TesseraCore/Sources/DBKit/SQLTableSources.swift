import Foundation

/// Lists the tables a read-only query uses — but only when that list is certain to
/// be complete. `SQLAutoQuote` needs to prove that a bare word names
/// no column, and a single source with unknown columns makes that impossible.
enum SQLTableSources {

    struct Table: Equatable {
        var schema: String?
        var name: String
    }

    /// Writes are absent on purpose: a wrong guess there stores garbage, while an
    /// unquoted value merely fails. So are routine bodies (`CREATE FUNCTION`, `DO`),
    /// whose parameters and variables are bare words too.
    private static let statements: Set<String> = ["SELECT", "EXPLAIN"]

    /// Keywords that end a FROM source list, so a later comma at the same
    /// depth separates something other than tables.
    private static let listEnds: Set<String> = [
        "SELECT", "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET",
        "UNION", "INTERSECT", "EXCEPT", "WINDOW", "RETURNING", "FETCH", "FOR",
    ]

    /// Every table in `sql`, or nil when some source's columns can't be known by
    /// name (a subquery, `VALUES`, CTE, table function) or the statement may write.
    static func tables(in sql: String, syntax: SQLSyntax) -> [Table]? {
        let text = SQLTokens(sql, syntax: syntax)
        guard SQLStatements.split(text).count(where: \.hasCode) == 1 else { return nil }
        let tokens = text.code()
        guard let first = tokens.first(where: { !$0.isSymbol("(") }),
              statements.contains(first.keyword) else { return nil }
        var tables: [Table] = []
        // Whether a comma starts another source, per parenthesis depth.
        var inList = [false]
        var i = 0
        while i < tokens.count {
            let previous = i > 0 ? tokens[i - 1] : nil
            var expectsSource = false
            let keyword = tokens[i].keyword
            switch tokens[i].kind {
            case .symbol where keyword == "(":
                inList.append(false)
            case .symbol where keyword == ")":
                if inList.count > 1 { inList.removeLast() }
            case .symbol where keyword == ",":
                expectsSource = inList[inList.count - 1]
            case .word:
                // `a.from` is a column, not a clause.
                guard previous?.isSymbol(".") != true else { break }
                switch keyword {
                // `EXPLAIN ANALYZE UPDATE` and `SELECT … INTO` write as well.
                case "WITH", "INSERT", "DELETE", "INTO":
                    return nil
                case "UPDATE":
                    // `FOR UPDATE` / `FOR NO KEY UPDATE` only lock.
                    guard previous?.isWord("FOR", "KEY") == true else { return nil }
                case "FROM":
                    inList[inList.count - 1] = true
                    expectsSource = true
                case "JOIN", "STRAIGHT_JOIN":
                    expectsSource = true
                default:
                    if listEnds.contains(keyword) { inList[inList.count - 1] = false }
                }
            default:
                break
            }
            i += 1
            guard expectsSource else { continue }
            guard let (table, end) = source(tokens, at: i) else { return nil }
            tables.append(table)
            i = end
        }
        return tables
    }

    /// The table reference starting at `start` and the index after it. Nil for a
    /// parenthesized source, a function call, or an alias that renames columns.
    private static func source(_ tokens: [SQLCodeToken], at start: Int) -> (Table, Int)? {
        var i = start
        if i < tokens.count, tokens[i].isWord("ONLY") { i += 1 }
        var parts: [String] = []
        while i < tokens.count, let name = tokens[i].name {
            parts.append(name)
            i += 1
            guard i < tokens.count, tokens[i].isSymbol(".") else { break }
            i += 1
        }
        guard let name = parts.last else { return nil }
        let table = Table(schema: parts.dropLast().last, name: name)
        if i < tokens.count, tokens[i].isSymbol("(") { return nil }
        // `users AS u(a, b)` / `users u(a, b)` rename the columns.
        var alias = i
        if alias < tokens.count, tokens[alias].isWord("AS") { alias += 1 }
        if alias + 1 < tokens.count, let word = tokens[alias].name,
           tokens[alias + 1].isSymbol("("),
           !["USING", "ON", "WHERE"].contains(word.uppercased()) {
            return nil
        }
        return (table, i)
    }
}
