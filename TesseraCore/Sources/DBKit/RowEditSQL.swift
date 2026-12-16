import Foundation

/// The single source table a result maps to, enabling in-place editing.
public struct EditSource: Equatable, Sendable {
    public var schema: String
    public var table: String
    public var primaryKeys: [String]
    /// Columns the database fills itself (serial/identity/AUTO_INCREMENT/generated); inserts
    /// omit them and the grid shows a "(generated)" placeholder.
    public var autoIncrementColumns: [String]

    public init(schema: String, table: String, primaryKeys: [String], autoIncrementColumns: [String]) {
        self.schema = schema
        self.table = table
        self.primaryKeys = primaryKeys
        self.autoIncrementColumns = autoIncrementColumns
    }
}

/// Pure SQL generation for in-place grid edits: which results are editable, and the
/// UPDATE/DELETE/INSERT statements a set of pending changes commits to. No UI, no
/// live connection — just text, so it is exhaustively unit-testable.
public enum RowEditSQL {

    // MARK: Editable-source detection

    /// Clauses that can follow the table without changing which rows it stands for.
    private static let clausesAfterTable: Set<String> = ["WHERE", "ORDER", "LIMIT", "OFFSET", "FETCH", "FOR"]
    /// Anything here means a result row is not simply a row of the table.
    private static let combiningKeywords: Set<String> = [
        "JOIN", "STRAIGHT_JOIN", "GROUP", "HAVING", "DISTINCT", "UNION", "INTERSECT", "EXCEPT",
        "MINUS", "WINDOW", "INTO",
    ]

    /// Whether `sql` is a plain single-table `SELECT *` that can be written back, and
    /// the table/keys it targets. Edits are written to whatever this returns, so any
    /// doubt — a second source, a set operation, a name that fits several tables —
    /// makes the result read-only. A primary key must be present in `columns` to target
    /// rows reliably; a keyless table falls back to matching all columns.
    public static func detectEditSource(sql: String, columns: [ColumnDescriptor],
                                        schema: DatabaseTree?, dialect: any SQLDialect) -> EditSource? {
        let source = SQLTokens(sql, syntax: dialect.syntax)
        let statements = SQLStatements.split(source).filter(\.hasCode)
        guard statements.count == 1 else { return nil }
        let code = source.code(in: statements[0].range)
        guard code.first?.isWord("SELECT") == true,
              !code.contains(where: { $0.depth == 0 && $0.kind == .word && combiningKeywords.contains($0.keyword) }),
              let from = code.firstIndex(where: { $0.depth == 0 && $0.isWord("FROM") }),
              isPlainStar(code[1..<from]),
              let reference = tableReference(code[(from + 1)...]),
              let (namespace, table) = resolve(reference, columns: columns, in: schema, dialect: dialect)
        else { return nil }

        let primaryKeys = table.columns.filter(\.isPrimaryKey).map(\.name)
        guard primaryKeys.allSatisfy(Set(columns.map(\.name)).contains) else { return nil }
        return EditSource(schema: namespace, table: table.name, primaryKeys: primaryKeys,
                          autoIncrementColumns: table.columns.filter(\.isAutoIncrement).map(\.name))
    }

    /// `*` or `t.*`.
    private static func isPlainStar(_ projection: ArraySlice<SQLCodeToken>) -> Bool {
        guard projection.last?.isSymbol("*") == true else { return false }
        let qualifier = projection.dropLast()
        if qualifier.isEmpty { return true }
        return qualifier.count % 2 == 0 && qualifier.enumerated().allSatisfy { offset, token in
            offset % 2 == 0 ? token.name != nil : token.isSymbol(".")
        }
    }

    private struct TableReference {
        var schema: SQLCodeToken?
        var table: SQLCodeToken
    }

    /// The one table after FROM, or nil when there is more to it than that.
    private static func tableReference(_ tokens: ArraySlice<SQLCodeToken>) -> TableReference? {
        var rest = tokens.prefix { !($0.depth == 0 && $0.kind == .word && clausesAfterTable.contains($0.keyword)) }
        if rest.first?.isWord("ONLY") == true { rest = rest.dropFirst() }
        var parts: [SQLCodeToken] = []
        while let token = rest.first, token.name != nil {
            parts.append(token)
            rest = rest.dropFirst()
            guard rest.first?.isSymbol(".") == true else { break }
            rest = rest.dropFirst()
        }
        guard let table = parts.last,
              !rest.contains(where: { $0.depth == 0 && $0.isSymbol(",") }),
              rest.first?.isSymbol("(") != true else { return nil }
        return TableReference(schema: parts.dropLast().last, table: table)
    }

    private static func resolve(_ reference: TableReference, columns: [ColumnDescriptor],
                                in schema: DatabaseTree?, dialect: any SQLDialect) -> (String, SchemaTable)? {
        let candidates = (schema?.schemas ?? [])
            .filter { namespace in
                reference.schema.map { matches(namespace.name, $0, dialect: dialect) } ?? true
            }
            .flatMap { namespace in namespace.tables.map { (namespace.name, $0) } }

        let origins = Set(columns.map(\.origin))
        // The server knows which table it read, search path and all.
        if origins.count == 1, case .id(let id)? = origins.first ?? nil {
            return candidates.first { $0.1.serverID == id }
        }
        var named = candidates.filter { matches($0.1.name, reference.table, dialect: dialect) }
        if named.isEmpty, !dialect.hasSchemaLayer, let name = reference.table.name {
            named = candidates.filter { $0.1.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        guard named.count == 1 else { return nil }
        let (namespace, table) = named[0]
        guard origins.contains(where: { $0 != nil }) else { return named[0] }
        // MySQL names the tables underneath a view, so a view has only its name to go by.
        guard table.kind != .view else { return named[0] }
        guard origins.count == 1, case .name(let schemaName, let name)? = origins.first ?? nil,
              schemaName.caseInsensitiveCompare(namespace) == .orderedSame,
              name.caseInsensitiveCompare(table.name) == .orderedSame else { return nil }
        return named[0]
    }

    /// Postgres folds an unquoted name to lowercase; elsewhere it stands as written.
    private static func matches(_ name: String, _ token: SQLCodeToken, dialect: any SQLDialect) -> Bool {
        guard let written = token.name else { return false }
        return name == (dialect.hasSchemaLayer && token.kind == .word ? written.lowercased() : written)
    }

    // MARK: Cell edit tracking

    /// Updates the pending edits for one cell of a fetched row, mirroring how the grid
    /// records a manual edit: an edit back to the original value (or a no-op NULL) is
    /// dropped, otherwise recorded. A `nil` inner value records "set to SQL NULL"
    /// (distinct from removing the key, which reverts the cell). Returns the new edits
    /// for that row, or nil when the row has none left.
    public static func applyingEdit(to rowEdits: [String: String?]?, column: String,
                                    newValue: String?, original: String?) -> [String: String?]? {
        var edits = rowEdits ?? [:]
        if let newValue {
            if original != nil, newValue == original {
                edits[column] = nil                     // edited back to original → drop
            } else {
                edits[column] = newValue
            }
        } else if original == nil {
            edits[column] = nil                         // already NULL → drop the no-op
        } else {
            edits.updateValue(nil, forKey: column)      // set to SQL NULL
        }
        return edits.isEmpty ? nil : edits
    }

    /// What ending an edit of a cell records, or nil when the text is only what the cell
    /// showed all along. `current` is nil for a cell of a new row that was never filled in,
    /// which looks empty; a NULL looks like the word.
    public static func typed(_ text: String, over current: Cell?) -> Cell? {
        let shown = current.map { $0.text ?? "NULL" } ?? ""
        return text == shown ? nil : Cell(text)
    }

    /// The values a new row takes over from an existing one, pending edits included.
    /// Columns the database fills in stay out.
    public static func copiedValues(of row: [Cell], edits: [String: String?]?, columns: [ColumnDescriptor],
                                    source: EditSource?) -> [String: Cell] {
        let supplied = Set(source?.autoIncrementColumns ?? [])
        var values: [String: Cell] = [:]
        for (column, cell) in zip(columns, row) where !supplied.contains(column.name) {
            values[column.name] = edits?[column.name].map { Cell($0) } ?? cell
        }
        return values
    }

    // MARK: Statement generation

    /// Qualified, quoted `schema.table` for the source.
    public static func qualifiedTable(_ source: EditSource, dialect: any SQLDialect) -> String {
        "\(dialect.quote(source.schema)).\(dialect.quote(source.table))"
    }

    /// The UPDATE/DELETE/INSERT statements for the pending changes, in commit order
    /// (deletes, then updates grouped by identical change-set, then inserts). Rows
    /// with identical edits collapse into a single `… WHERE pk IN (…)`; without a
    /// primary key the WHERE matches all selected columns.
    public static func statements(source: EditSource, result: QueryResult,
                                  edits: [Int: [String: String?]], deletes: Set<Int>,
                                  inserts: [[String: Cell]], dialect: any SQLDialect) -> [String] {
        steps(source: source, result: result, edits: edits, deletes: deletes, inserts: inserts,
              dialect: dialect).map(\.sql)
    }

    /// `statements` with the number of rows each is meant to touch. Without a key a row
    /// can only be matched by its values, which a twin outside the page shares.
    public static func steps(source: EditSource, result: QueryResult,
                             edits: [Int: [String: String?]], deletes: Set<Int>,
                             inserts: [[String: Cell]], dialect: any SQLDialect) -> [TransactionStep] {
        let table = qualifiedTable(source, dialect: dialect)
        let keyColumns = source.primaryKeys.isEmpty ? result.columns.map(\.name) : source.primaryKeys
        var steps: [TransactionStep] = []

        let deleteRows = deletes.sorted()
        if !deleteRows.isEmpty {
            for match in rowMatches(rows: deleteRows, keyColumns: keyColumns, result: result, dialect: dialect) {
                steps.append(TransactionStep(sql: "DELETE FROM \(table) WHERE \(match.clause);",
                                             expectedRows: match.rows.count))
            }
        }

        for group in editGroups(edits, skipping: deletes) {
            let setClause = updateSetClause(group.changes, result: result, dialect: dialect)
            for match in rowMatches(rows: group.rows, keyColumns: keyColumns, result: result, dialect: dialect) {
                steps.append(TransactionStep(sql: "UPDATE \(table) SET \(setClause) WHERE \(match.clause);",
                                             expectedRows: match.rows.count))
            }
        }

        for values in inserts {
            steps.append(TransactionStep(sql: insertStatement(table: table, values: values, source: source,
                                                              result: result, dialect: dialect),
                                         expectedRows: 1))
        }
        return steps
    }

    /// Pending updates grouped by identical change-set (rows deleted are skipped),
    /// ordered by their lowest row index — the grouping `statements` and the UI
    /// change panel share.
    public static func editGroups(_ edits: [Int: [String: String?]], skipping deletes: Set<Int>)
        -> [(changes: [String: String?], rows: [Int])] {
        var groups: [String: (changes: [String: String?], rows: [Int])] = [:]
        for (row, changes) in edits where !deletes.contains(row) {
            // "s"/"n" prefix keeps a cell set to NULL distinct from any real text.
            let key = changes.sorted { $0.key < $1.key }
                .map { "\($0.key)\u{1}\($0.value.map { "s\($0)" } ?? "n")" }.joined(separator: "\u{2}")
            groups[key, default: (changes, [])].rows.append(row)
        }
        return groups.values
            .map { (changes: $0.changes, rows: $0.rows.sorted()) }
            .sorted { ($0.rows.min() ?? 0) < ($1.rows.min() ?? 0) }
    }

    /// `col = value, …` for an UPDATE, columns in name order.
    public static func updateSetClause(_ changes: [String: String?], result: QueryResult,
                                       dialect: any SQLDialect) -> String {
        changes.sorted { $0.key < $1.key }
            .map { "\(dialect.quote($0.key)) = \(literal($0.value, columnName: $0.key, result: result, dialect: dialect))" }
            .joined(separator: ", ")
    }

    /// A single `INSERT INTO …` (or the dialect's empty-row form). Auto-increment
    /// columns and columns the user never set are omitted so their defaults apply; one set
    /// to NULL is written out, or a default would take its place.
    public static func insertStatement(table: String, values: [String: Cell], source: EditSource,
                                       result: QueryResult, dialect: any SQLDialect) -> String {
        let autoInc = Set(source.autoIncrementColumns)
        let cols = result.columns.map(\.name).filter { !autoInc.contains($0) && values[$0] != nil }
        guard !cols.isEmpty else { return dialect.emptyInsert(table: table) }
        let colList = cols.map { dialect.quote($0) }.joined(separator: ", ")
        let valList = cols.map { literal(values[$0]!.text, columnName: $0, result: result, dialect: dialect) }.joined(separator: ", ")
        return "INSERT INTO \(table) (\(colList)) VALUES (\(valList));"
    }

    /// A WHERE clause and the rows of the result it stands for.
    public struct RowMatch: Equatable, Sendable {
        public var clause: String
        public var rows: [Int]
    }

    /// WHERE clauses for the given rows: one `col IN (…)` when the key is a single
    /// column with no NULLs, otherwise one AND-clause per distinct row.
    public static func rowMatches(rows: [Int], keyColumns: [String], result: QueryResult,
                           dialect: any SQLDialect) -> [RowMatch] {
        // Name → column index once, not per row: a keyless table uses every column
        // as key, which made this O(rows · columns²).
        let indexByName = Dictionary(result.columns.enumerated().map { ($1.name, $0) },
                                     uniquingKeysWith: { first, _ in first })
        func column(_ name: String, _ index: Int) -> String {
            dialect.comparable(dialect.quote(name), typeName: result.columns[index].typeName)
        }
        if keyColumns.count == 1, let name = keyColumns.first, let index = indexByName[name] {
            let values = rows.compactMap { row -> String? in
                guard row < result.rows.count, index < result.rows[row].count,
                      let text = result.rows[row][index].text else { return nil }
                return literal(text, columnName: name, result: result, dialect: dialect)
            }
            if values.count == rows.count, !values.isEmpty {
                return [RowMatch(clause: "\(column(name, index)) IN (\(values.joined(separator: ", ")))",
                                 rows: rows)]
            }
        }
        var matches: [RowMatch] = []
        var positions: [String: Int] = [:]
        for row in rows {
            let clause = keyColumns.compactMap { name -> String? in
                guard let index = indexByName[name],
                      row < result.rows.count, index < result.rows[row].count else { return nil }
                guard let text = result.rows[row][index].text else { return "\(dialect.quote(name)) IS NULL" }
                return "\(column(name, index)) = \(literal(text, columnName: name, result: result, dialect: dialect))"
            }.joined(separator: " AND ")
            // Never a statement without a condition: it would hit the whole table.
            guard !clause.isEmpty else { continue }
            if let position = positions[clause] {
                matches[position].rows.append(row)
            } else {
                positions[clause] = matches.count
                matches.append(RowMatch(clause: clause, rows: [row]))
            }
        }
        return matches
    }

    // MARK: Value literals

    /// A SQL literal for `value`, typed by its column: see `SQLTypes.literal`.
    public static func literal(_ value: String?, columnName: String, result: QueryResult,
                               dialect: any SQLDialect) -> String {
        let typeName = result.columns.first { $0.name == columnName }?.typeName ?? ""
        return SQLTypes.literal(value, typeName: typeName, dialect: dialect)
    }
}

/// Pure SQL generation for the data-view grid: the generated `SELECT *` (with
/// filter/sort/paging) and the header-click `ORDER BY` rewrite of a free-form query.
public enum DataViewSQL {
    /// One column of a header sort.
    public struct SortKey: Equatable, Sendable {
        public var column: String
        public var ascending: Bool
        public init(column: String, ascending: Bool) {
            self.column = column
            self.ascending = ascending
        }
    }

    /// The generated `SELECT * FROM schema.table` for a data view, folding in the
    /// filter, sort, and page limit. `unlimited` drops the paging cap (streamed export).
    /// `tieBreakers` (the primary key) follow the sort, so that every page of an OFFSET
    /// walk is cut from the same order and no row repeats or goes missing.
    public static func select(schema: String, table: String, filter: String,
                              sortOrder: [SortKey], limit: Int?, offset: Int?,
                              tieBreakers: [String] = [], unlimited: Bool, dialect: any SQLDialect) -> String {
        var sql = "SELECT * FROM \(dialect.quote(schema)).\(dialect.quote(table))"
        // A closing `;` or comment would cut off whatever comes after it.
        let filter = SQLText.withoutTerminator(filter, syntax: dialect.syntax)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty { sql += " WHERE \(filter)" }
        let order = sortOrder.map { "\(dialect.quote($0.column)) \($0.ascending ? "ASC" : "DESC")" }
            + tieBreakers.filter { key in !sortOrder.contains { $0.column == key } }.map { dialect.quote($0) }
        if !order.isEmpty { sql += " ORDER BY " + order.joined(separator: ", ") }
        if !unlimited, let limit {
            sql += " LIMIT \(limit)"
            if let offset, offset > 0 { sql += " OFFSET \(offset)" }
        }
        return sql
    }

    /// The `SELECT count(*)` matching `select(...)`'s filter, for "N of TOTAL".
    public static func count(schema: String, table: String, filter: String,
                             dialect: any SQLDialect) -> String {
        var sql = "SELECT count(*) FROM \(dialect.quote(schema)).\(dialect.quote(table))"
        // A closing `;` or comment would cut off whatever comes after it.
        let filter = SQLText.withoutTerminator(filter, syntax: dialect.syntax)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !filter.isEmpty { sql += " WHERE \(filter)" }
        return sql
    }

    /// Clauses that come after ORDER BY.
    private static let clausesAfterOrderBy: Set<String> = ["LIMIT", "OFFSET", "FETCH", "FOR", "LOCK", "INTO"]

    /// Replaces the statement's own `ORDER BY` (a subquery's or window's is left alone),
    /// keeping whatever follows it. An empty `sortOrder` removes ordering.
    public static func rewriteOrderBy(_ sql: String, sortOrder: [SortKey], dialect: any SQLDialect) -> String {
        let source = SQLTokens(sql, syntax: dialect.syntax)
        let code = source.code()
        guard let last = code.last else { return sql }
        func isTail(_ token: SQLCodeToken) -> Bool {
            token.depth == 0 && token.kind == .word && clausesAfterOrderBy.contains(token.keyword)
        }
        let order = code.indices.dropLast().first {
            code[$0].depth == 0 && code[$0].isWord("ORDER") && code[$0 + 1].isWord("BY")
        }
        let from = code.firstIndex { $0.depth == 0 && $0.isWord("FROM") } ?? 0
        let tail = code[(order ?? from)...].first(where: isTail)

        // The clause goes after the last token before the tail, so a trailing comment
        // can't swallow it. What an existing ORDER BY covered is dropped.
        let before = order.map { code[..<$0].last } ?? code.last { $0.range.upperBound <= (tail?.range.lowerBound ?? .max) }
        guard let head = before?.range.upperBound else { return sql }
        let resume = order == nil ? head
            : code.last { $0.range.upperBound <= (tail?.range.lowerBound ?? last.range.upperBound) }!.range.upperBound
        var output = source.text(0..<head)
        if !sortOrder.isEmpty {
            output += " ORDER BY " + sortOrder
                .map { "\(dialect.quote($0.column)) \($0.ascending ? "ASC" : "DESC")" }
                .joined(separator: ", ")
        }
        return output + source.text(resume..<source.units.count)
    }
}
