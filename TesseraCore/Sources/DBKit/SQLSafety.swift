import Foundation

/// Flags statements that can destroy a lot of data, so the UI can confirm first.
public enum SQLSafety {
    public enum Risk: String, Sendable, Equatable {
        case deleteWithoutWhere
        case updateWithoutWhere
        case drop
        /// `ALTER … DROP COLUMN/PARTITION` — data goes, the table stays.
        case dropColumn
        case truncate
        /// Redis FLUSHDB/FLUSHALL — wipes the whole keyspace.
        case flush
    }

    public struct Warning: Sendable, Equatable, Identifiable {
        public let risk: Risk
        public let statement: String
        public var id: String { "\(risk.rawValue)|\(statement)" }
    }

    /// Every destructive statement in `sql`. String literals and comments are ignored,
    /// so `-- DROP TABLE x` or `'delete from'` don't trigger a false alarm.
    public static func warnings(in sql: String, syntax: SQLSyntax) -> [Warning] {
        let source = SQLTokens(sql, syntax: syntax)
        return SQLStatements.split(source).filter(\.hasCode).compactMap { statement in
            let code = source.code(in: statement.range)
            guard let risk = risk(of: code[...]) ?? blockRisk(of: code, in: source, syntax: syntax) else { return nil }
            let text = source.text(statement.range).trimmingCharacters(in: .whitespacesAndNewlines)
            return Warning(risk: risk, statement: text)
        }
    }

    /// What a Postgres `DO $$ … $$` block would destroy: its body is a string, but it runs.
    private static func blockRisk(of statement: [SQLCodeToken], in source: SQLTokens,
                                  syntax: SQLSyntax) -> Risk? {
        guard statement.first?.isWord("DO") == true else { return nil }
        for token in statement where token.kind == .string {
            guard let range = source.dollarQuotedBody(token.range) else { continue }
            let body = SQLTokens(source.text(range), syntax: syntax)
            for part in SQLStatements.split(body).filter(\.hasCode) {
                let code = body.code(in: part.range)
                // `BEGIN DELETE …` and `IF … THEN DELETE …` start a statement midway.
                let starts = [0] + code.indices.dropLast()
                    .filter { code[$0].isWord("BEGIN", "THEN", "ELSE", "LOOP") }.map { $0 + 1 }
                if let risk = starts.lazy.compactMap({ risk(of: code[$0...]) }).first { return risk }
            }
        }
        return nil
    }

    private static func risk(of statement: ArraySlice<SQLCodeToken>) -> Risk? {
        guard let first = statement.first, first.kind == .word else { return nil }
        let rest = statement.dropFirst()
        switch first.keyword {
        case "EXPLAIN", "DESCRIBE", "DESC":
            // Only the analyzing form runs the statement.
            guard let verb = rest.firstIndex(where: { $0.depth == 0 && $0.kind == .word
                && !["ANALYZE", "VERBOSE", "FORMAT", "EXTENDED", "PARTITIONS"].contains($0.keyword)
                && !isFormatValue($0, in: statement) }) else { return nil }
            return statement[..<verb].contains { $0.isWord("ANALYZE") } ? risk(of: statement[verb...]) : nil
        case "ANALYZE":
            // MariaDB's `ANALYZE [FORMAT=JSON] DELETE …` executes; elsewhere it's statistics.
            guard let verb = rest.firstIndex(where: { $0.isWord("DELETE", "UPDATE", "WITH") }) else { return nil }
            return risk(of: statement[verb...])
        case "DROP":
            return rest.first?.isWord("PREPARE") == true ? nil : .drop
        case "TRUNCATE":
            return .truncate
        case "ALTER":
            // `ALTER PUBLICATION … DROP TABLE` and the like only edit a definition.
            return rest.prefix(3).contains { $0.isWord("TABLE", "TYPE") } ? alterRisk(rest) : nil
        default:
            return unfilteredWrite(in: statement)
        }
    }

    /// `JSON` in `EXPLAIN ANALYZE FORMAT=JSON DELETE …`.
    private static func isFormatValue(_ token: SQLCodeToken, in statement: ArraySlice<SQLCodeToken>) -> Bool {
        guard let index = statement.firstIndex(where: { $0.range == token.range }),
              index >= statement.startIndex + 2 else { return false }
        return statement[index - 1].isSymbol("=") && statement[index - 2].isWord("FORMAT")
    }

    /// Things an ALTER can drop without losing a row.
    private static let harmlessDrops: Set<String> = [
        "CONSTRAINT", "INDEX", "KEY", "PRIMARY", "FOREIGN", "CHECK", "DEFAULT", "NOT",
        "IDENTITY", "EXPRESSION",
    ]

    private static func alterRisk(_ tokens: ArraySlice<SQLCodeToken>) -> Risk? {
        for (index, token) in zip(tokens.indices, tokens) where token.depth == 0 {
            let next = tokens.index(after: index)
            guard next < tokens.endIndex else { break }
            if token.isWord("DROP"), !harmlessDrops.contains(tokens[next].keyword) { return .dropColumn }
            if token.isWord("TRUNCATE"), tokens[next].isWord("PARTITION") { return .truncate }
        }
        return nil
    }

    /// A DELETE or UPDATE with no WHERE of its own — the statement itself or one in a
    /// CTE. A WHERE inside a subquery doesn't count: it doesn't limit the write.
    private static func unfilteredWrite(in statement: ArraySlice<SQLCodeToken>) -> Risk? {
        for (index, token) in zip(statement.indices, statement)
        where token.isWord("DELETE", "UPDATE") && startsStatement(at: index, in: statement) {
            let scope = statement[index...].dropFirst().prefix { $0.depth >= token.depth }
            if scope.contains(where: { $0.depth == token.depth && $0.isWord("WHERE") }) { continue }
            return token.keyword == "DELETE" ? .deleteWithoutWhere : .updateWithoutWhere
        }
        return nil
    }

    /// Tells the verb of a statement from `FOR UPDATE`, `ON CONFLICT DO UPDATE` or
    /// `ON DELETE CASCADE`.
    private static func startsStatement(at index: Int, in statement: ArraySlice<SQLCodeToken>) -> Bool {
        guard index > statement.startIndex else { return true }
        let previous = statement[index - 1]
        if previous.isSymbol("(") { return true }
        // After the CTE list: `WITH a AS (…) DELETE FROM t`.
        return previous.isSymbol(")") && statement.first?.isWord("WITH") == true
            && statement[index].depth == 0
    }
}
