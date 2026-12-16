import Foundation

/// Follows what a connection's statements leave behind on it: the transaction they
/// open and whether anything else (a temporary table, a `SET`) would be lost with it.
public struct SQLSessionState: Sendable, Equatable {
    public private(set) var transaction: TransactionState = .none
    /// True once the connection can't be silently swapped for a new one.
    public var isDisposable: Bool { transaction == .none && !hasSettings }
    private var hasSettings = false

    public init() {}

    /// Statements that always leave something behind on the session.
    private static let sessionStatements: Set<String> = [
        "USE", "PREPARE", "DECLARE", "LISTEN", "LOCK", "ATTACH",
    ]

    /// Records a statement the server accepted. `serverState` is the transaction as
    /// the server reports it; without it the state follows from the statement, by the
    /// rules Postgres applies.
    public mutating func succeeded(_ sql: String, syntax: SQLSyntax,
                                   serverState: TransactionState? = nil) {
        let code = SQLTokens(sql, syntax: syntax).code()
        guard let first = code.first else { return }
        if first.isWord("DISCARD"), code.dropFirst().first?.isWord("ALL") == true { hasSettings = false }
        if Self.sessionStatements.contains(first.keyword)
            || (first.isWord("SET") && code.dropFirst().first?.isWord("LOCAL", "TRANSACTION", "CONSTRAINTS") != true)
            || (first.isWord("LOAD") && code.dropFirst().first?.isWord("DATA", "XML") != true)
            || (first.isWord("PRAGMA") && code.contains { $0.isSymbol("=") })
            || (first.isWord("CREATE") && code.prefix { !$0.isWord("TABLE", "VIEW", "SEQUENCE") }
                .contains { $0.isWord("TEMP", "TEMPORARY") })
            || code.contains(where: { $0.name?.lowercased() == "set_config" })
            || assignsVariable(code) {
            hasSettings = true
        }
        transaction = serverState ?? Self.following(transaction, code: code)
    }

    /// Records a statement the server rejected. Postgres fails the whole transaction
    /// with it; elsewhere the caller passes what the server reports.
    public mutating func rejected(serverState: TransactionState? = nil) {
        transaction = serverState ?? (transaction == .none ? .none : .failed)
    }

    /// `SELECT @total := …`, `SELECT … INTO @x`.
    private func assignsVariable(_ code: [SQLCodeToken]) -> Bool {
        code.contains { $0.isSymbol("@") }
            && (code.contains { $0.isSymbol(":") } || code.contains { $0.isWord("INTO") })
    }

    private static func following(_ state: TransactionState, code: [SQLCodeToken]) -> TransactionState {
        func has(_ word: String) -> Bool { code.contains { $0.isWord(word) } }
        switch code[0].keyword {
        case "BEGIN", "START":
            return state == .none ? .open : state
        case "PREPARE" where code.dropFirst().first?.isWord("TRANSACTION") == true:
            return .none
        case "COMMIT", "END", "ROLLBACK", "ABORT":
            if has("PREPARED") { return state }
            if has("TO") { return .open }   // ROLLBACK TO SAVEPOINT
            let chains = zip(code, code.dropFirst()).contains { $0.isWord("AND") && $1.isWord("CHAIN") }
            return chains && state != .none ? .open : .none
        default:
            return state
        }
    }
}

public extension SQLText {
    /// Functions that only compute, so stopping a query that calls them loses nothing.
    private static let pureFunctions: Set<String> = [
        "count", "sum", "avg", "min", "max", "coalesce", "nullif", "greatest", "least",
        "lower", "upper", "length", "char_length", "octet_length", "trim", "ltrim", "rtrim", "btrim",
        "substring", "substr", "left", "right", "concat", "concat_ws", "replace", "position", "strpos",
        "split_part", "regexp_replace", "regexp_matches", "format", "md5", "initcap", "lpad", "rpad",
        "abs", "round", "ceil", "ceiling", "floor", "trunc", "mod", "power", "sqrt", "random", "sign",
        "now", "date", "date_trunc", "date_part", "extract", "age", "to_char", "to_date",
        "to_timestamp", "to_number", "make_date", "make_interval", "cast",
        "row_number", "rank", "dense_rank", "ntile", "lag", "lead", "first_value", "last_value",
        "array_agg", "string_agg", "json_agg", "jsonb_agg", "json_object_agg", "jsonb_object_agg",
        "json_build_object", "jsonb_build_object", "json_build_array", "jsonb_build_array",
        "to_json", "to_jsonb", "row_to_json", "jsonb_array_elements", "json_array_elements",
        "jsonb_array_elements_text", "json_array_elements_text", "jsonb_each", "jsonb_each_text",
        "jsonb_array_length", "jsonb_typeof", "jsonb_pretty", "jsonb_extract_path_text",
        "array_length", "cardinality", "unnest", "generate_series", "array_to_string",
        "string_to_array", "any", "all", "some", "exists", "encode", "decode", "bool_and", "bool_or",
        "pg_size_pretty", "pg_total_relation_size", "pg_relation_size", "pg_table_size",
        "format_type", "pg_get_expr", "pg_get_constraintdef", "pg_get_indexdef", "pg_get_viewdef",
    ]
    /// Words that take a parenthesis without calling anything.
    private static let parenthesizedWords: Set<String> = [
        "IN", "AS", "AND", "OR", "NOT", "ON", "USING", "OVER", "VALUES", "FROM", "JOIN", "WHERE",
        "SELECT", "UNION", "ALL", "EXCEPT", "INTERSECT", "BY", "FILTER", "WITHIN", "GROUP", "WHEN",
        "THEN", "ELSE", "CASE", "BETWEEN", "LIKE", "ILIKE", "IS", "LIMIT", "OFFSET", "HAVING",
        "LATERAL", "ARRAY", "ROW", "DISTINCT", "INTERVAL", "NUMERIC", "DECIMAL", "VARCHAR", "CHAR",
        "BIT", "SETS", "ROLLUP", "CUBE", "MATERIALIZED", "WITH", "TIMESTAMP", "TIME", "RETURNING",
    ]

    /// Whether `sql` reads and nothing else, so the server can be told to stop early.
    /// A function not known to be pure, a lock or a write inside a CTE says no.
    static func isPlainRead(_ sql: String, syntax: SQLSyntax) -> Bool {
        let code = SQLTokens(sql, syntax: syntax).code()
        guard ["SELECT", "VALUES", "TABLE"].contains(verb(of: code)),
              !code.contains(where: { $0.isWord("INSERT", "UPDATE", "DELETE", "MERGE", "INTO", "SHARE") })
        else { return false }
        return zip(code, code.dropFirst()).allSatisfy { name, next in
            guard next.isSymbol("("), let function = name.name else { return true }
            if name.kind == .word, parenthesizedWords.contains(name.keyword) { return true }
            return pureFunctions.contains(function.lowercased())
        }
    }
}
