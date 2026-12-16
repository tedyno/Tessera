import Foundation

/// One completion candidate: what to insert, what to show, and how to badge it.
/// Pure value type so the completion engine (and its tests) need no AppKit.
public struct SQLCompletionItem: Equatable, Sendable {
    public enum Kind: Sendable { case keyword, function, table, column, schema, join }

    /// A `tableName → alias` rewrite a JOIN completion carries, so existing
    /// `tableName.` qualifiers can be rebound to the new alias.
    public struct Rename: Equatable, Sendable {
        public var from: String
        public var to: String
        public init(from: String, to: String) { self.from = from; self.to = to }
    }

    /// The text written into the editor (identifiers arrive pre-quoted if needed).
    public var insert: String
    /// The name shown in the popup (unquoted).
    public var label: String
    /// Grey annotation: a column's type + key badges, a table's schema, etc.
    public var detail: String?
    public var kind: Kind
    /// Where the caret lands after inserting, as characters back from the end of
    /// `insert` (0 = end). Lets `count()` drop the caret between its parentheses.
    public var caretOffset: Int
    /// Set when this item aliases a table (a JOIN snippet).
    public var renameQualifier: Rename?

    public init(insert: String, label: String, detail: String?, kind: Kind,
                caretOffset: Int = 0, renameQualifier: Rename? = nil) {
        self.insert = insert
        self.label = label
        self.detail = detail
        self.kind = kind
        self.caretOffset = caretOffset
        self.renameQualifier = renameQualifier
    }
}

/// Schema-aware SQL completion: given the editor text and caret, produces the
/// replace range and ranked candidates (keywords, tables, columns, smart JOIN
/// snippets), plus the qualifier rewrites that keep aliased references valid.
/// Entirely pure — no AppKit, no editor — so it is unit-testable in isolation.
public struct SQLCompletionEngine {
    private struct ColumnInfo {
        let name: String
        let type: String
        let isPrimaryKey: Bool
        let isNullable: Bool
        let isIndexed: Bool
        /// Single-column FK target, if this column references one.
        let references: ForeignKeyTarget?
        /// A key/indexed column — ranked ahead of the rest in ON/WHERE positions.
        var isKey: Bool { isPrimaryKey || isIndexed || references != nil }
    }

    private struct TableInfo {
        let id: Int
        let schema: String
        let name: String
        let columns: [ColumnInfo]
        let approximateRowCount: Int?
    }

    private let dialect: any SQLDialect
    private let allTables: [TableInfo]
    /// Same-named tables of different schemas together, the default schema's first.
    private let tablesByLower: [String: [TableInfo]]
    private let tablesBySchemaLower: [String: [TableInfo]]
    private let schemaNames: [String]
    private let reserved: Set<String>

    /// `engine` selects the dialect (keywords, quoting, schema layer); Postgres
    /// stands in until a connection is chosen.
    /// `syntax` is how the connected server reads literals, when known.
    public init(schema: DatabaseTree?, engine: DatabaseKind?, syntax: SQLSyntax? = nil) {
        self.dialect = (engine ?? .postgres).dialect(syntax: syntax)
        self.reserved = dialect.reservedWords
        var all: [TableInfo] = []
        var byLower: [String: [TableInfo]] = [:]
        var bySchema: [String: [TableInfo]] = [:]
        var names: [String] = []
        for namespace in schema?.schemas ?? [] {
            names.append(namespace.name)
            for table in namespace.tables {
                let indexed = Set(table.indexes.flatMap(\.columns).map { $0.lowercased() })
                let info = TableInfo(id: all.count, schema: namespace.name, name: table.name,
                                     columns: table.columns.map {
                                         ColumnInfo(name: $0.name, type: $0.dataType,
                                                    isPrimaryKey: $0.isPrimaryKey,
                                                    isNullable: $0.isNullable,
                                                    isIndexed: $0.isPrimaryKey || indexed.contains($0.name.lowercased()),
                                                    references: $0.references)
                                     },
                                     approximateRowCount: table.approximateRowCount)
                all.append(info)
                if Self.isDefaultSchema(namespace.name) {
                    byLower[table.name.lowercased(), default: []].insert(info, at: 0)
                } else {
                    byLower[table.name.lowercased(), default: []].append(info)
                }
                bySchema[namespace.name.lowercased(), default: []].append(info)
            }
        }
        self.allTables = all
        self.tablesByLower = byLower
        self.tablesBySchemaLower = bySchema
        self.schemaNames = names
    }

    /// The schema Postgres looks in for a bare name.
    private static func isDefaultSchema(_ name: String) -> Bool { name.lowercased() == "public" }

    private func table(named name: String, schema: String? = nil) -> TableInfo? {
        let candidates = tablesByLower[name.lowercased()] ?? []
        guard let schema else { return candidates.first }
        return candidates.first { $0.schema.lowercased() == schema.lowercased() }
    }

    // MARK: Entry points

    /// What surrounds the caret: the word being typed and the code in front of it.
    private struct Position {
        /// What a candidate replaces, an opening quote included.
        var range: NSRange
        var partial: String
        /// The word was opened with a quote, so only a name fits.
        var isQuoted = false
        var before: [SQLCodeToken]
        /// A parenthesis follows, so a function needs none of its own.
        var isCall: Bool

        var last: SQLCodeToken? { before.last }

        /// `sales.orders.` → the names before the final dot, and where they start.
        var qualifier: (path: [String], start: Int)? {
            guard before.last?.isSymbol(".") == true else { return nil }
            var path: [String] = []
            var start = before[before.count - 1].range.lowerBound
            var index = before.count - 1
            while index > 0, before[index].isSymbol("."), let name = before[index - 1].name {
                path.insert(name, at: 0)
                start = before[index - 1].range.lowerBound
                index -= 2
                if index < 0 { break }
            }
            return (path, start)
        }
    }

    /// Nil inside a string or a comment, where nothing is completed.
    private func position(in text: String, caret: Int) -> Position? {
        let ns = text as NSString
        guard caret > 0, caret <= ns.length else { return nil }
        let prefix = SQLTokens(ns.substring(to: caret), syntax: dialect.syntax)
        guard let last = prefix.tokens.last else {
            return Position(range: NSRange(location: caret, length: 0), partial: "", before: [], isCall: false)
        }
        switch last.kind {
        case .string where !last.isClosed: return nil
        case .comment:
            let isLine = prefix.units[last.range.lowerBound] != 47   // "/"
            if !last.isClosed || (isLine && last.range.upperBound == caret) { return nil }
        default: break
        }
        let next = caret < ns.length ? ns.substring(with: NSRange(location: caret, length: 1)) : ""
        if last.kind == .quotedIdentifier, !last.isClosed {
            let open = ns.substring(with: NSRange(location: last.range.lowerBound, length: 1))
            let closes = next == (open == "[" ? "]" : open)
            return Position(range: NSRange(location: last.range.lowerBound,
                                           length: caret - last.range.lowerBound + (closes ? 1 : 0)),
                            partial: String(prefix.text(last).dropFirst()), isQuoted: true,
                            before: prefix.code(in: 0..<last.range.lowerBound), isCall: false)
        }
        let range = SQLText.identifierRange(in: text, caret: caret)
        return Position(range: range, partial: ns.substring(with: range),
                        before: prefix.code(in: 0..<range.location), isCall: next == "(")
    }

    /// The replace range and candidates for `caret` in `text`. Returns an empty
    /// list (and a zero-length range) inside a string or comment or at the very start.
    public func complete(text: String, caret: Int, forced: Bool) -> (range: NSRange, items: [SQLCompletionItem]) {
        guard let position = position(in: text, caret: caret) else {
            return (NSRange(location: caret, length: 0), [])
        }
        let (override, items) = completionItems(at: position, context: context(of: text, caret: caret),
                                                forced: forced)
        return (override ?? position.range, items)
    }

    /// Completion for the data grid's standalone WHERE filter, evaluated against one
    /// known `table`. Offers that table's columns (with the same type / PK / FK /
    /// NOT NULL badges the editor shows), the operators and scalar functions a bare
    /// predicate uses, and — when the schema hasn't loaded yet — `fallbackColumns`
    /// as plain names. Reuses the editor's ranking so the filter feels identical.
    /// Clause-structure keywords (SELECT / FROM / JOIN / …) and other tables are
    /// deliberately excluded: a WHERE fragment can't use them.
    public func completeFilter(text: String, caret: Int, table: String?, schema: String? = nil,
                               fallbackColumns: [String] = [], forced: Bool)
        -> (range: NSRange, items: [SQLCompletionItem]) {
        guard let position = position(in: text, caret: caret) else {
            return (NSRange(location: caret, length: 0), [])
        }
        let range = position.range
        let partial = position.partial
        let query = partial.lowercased()
        let tableInfo = table.flatMap { self.table(named: $0, schema: schema) ?? self.table(named: $0) }
        var pool: [(item: SQLCompletionItem, priority: Int)] = []

        if position.last?.isSymbol(".") == true {
            // `col.` — a qualified reference. Offer the named table's columns (or the
            // filtered table's, when the qualifier is its own name); a decimal like
            // `1.` is not a qualifier.
            guard let path = position.qualifier?.path, let name = path.last else { return (range, []) }
            let isOwnName = name.lowercased() == tableInfo?.name.lowercased()
            let target = isOwnName ? tableInfo : self.table(named: name, schema: path.dropLast().last) ?? tableInfo
            pool = (target?.columns ?? []).map { (columnItem($0), 0) }
        } else {
            // Free position: stay quiet until a prefix is typed (or ⌃Space forces it).
            guard !partial.isEmpty || forced else { return (range, []) }
            if let tableInfo {
                pool = tableInfo.columns.map { (columnItem($0), 0) }
            } else {
                pool = fallbackColumns.map {
                    (SQLCompletionItem(insert: quoteIfNeeded($0), label: $0, detail: nil, kind: .column), 0)
                }
            }
            if !position.isQuoted { pool += filterKeywordPool(at: position) }
        }

        // A fully typed name means the user is done — hide the popup so Return submits
        // the filter instead of committing a cousin candidate.
        if !query.isEmpty, pool.contains(where: { $0.item.label.lowercased() == query }) {
            return (range, [])
        }
        return (range, rankAndDedupe(pool, query: query))
    }

    /// The identifier scope of a statement for `SQLAutoQuote`: column types across
    /// the tables the statement references (first match wins on name clashes), and
    /// every name — column, table, alias — a bare word could legitimately mean.
    /// Empty, so nothing gets quoted, for writes and when any source is unknown.
    public func statementScope(_ text: String) -> SQLAutoQuote.Scope {
        let empty = SQLAutoQuote.Scope(columnTypes: [:], identifiers: [], isStatement: true)
        guard let sources = SQLTableSources.tables(in: text, syntax: dialect.syntax) else { return empty }
        var types: [String: String] = [:]
        let tokens = SQLTokens(text, syntax: dialect.syntax)
        var names = Set(SQLTableUses.uses(of: tokens.code(), in: tokens, reserved: reserved)
            .compactMap { $0.alias?.lowercased() })
        for source in sources {
            // Unqualified, the search path decides between same-named tables, so
            // the names of all of them count.
            let candidates = allTables.filter {
                $0.name.lowercased() == source.name.lowercased()
                    && (source.schema == nil || $0.schema.lowercased() == source.schema?.lowercased())
            }
            guard !candidates.isEmpty, candidates.allSatisfy({ !$0.columns.isEmpty }) else { return empty }
            names.insert(source.name.lowercased())
            for column in candidates.flatMap(\.columns) {
                let key = column.name.lowercased()
                types[key] = types[key] ?? column.type
                names.insert(key)
            }
        }
        return SQLAutoQuote.Scope(columnTypes: types, identifiers: names, isStatement: true)
    }

    /// Rewrites `from.` qualifiers to `to.` within the statement at `caret`,
    /// skipping any inside `excluding` (the just-inserted text). Returns the new
    /// text and adjusted caret, or nil when nothing changes.
    public func rename(text: String, from: String, to: String,
                       caret: Int, excluding: NSRange) -> (text: String, caret: Int)? {
        guard from.lowercased() != to.lowercased() else { return nil }
        let ns = text as NSString
        let scope = SQLStatements.outline(of: text, syntax: dialect.syntax).range(at: caret)
            ?? NSRange(location: 0, length: ns.length)
        // Not after a dot: `public.users.id` names the table through its schema.
        let name = NSRegularExpression.escapedPattern(for: from)
        let quoted = NSRegularExpression.escapedPattern(for: dialect.quote(from))
        let pattern = "(?<![.\\w$])(?:\(name)|\(quoted))(?=\\.)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        // Matched on a masked copy: `'users.csv'` is data, not a reference.
        let targets = regex.matches(in: SQLText.maskedUTF16(text, syntax: dialect.syntax), range: scope)
            .map(\.range)
            .filter { NSIntersectionRange($0, excluding).length == 0 }
        guard !targets.isEmpty else { return nil }
        var newCaret = caret
        let mutable = NSMutableString(string: text)
        // Back-to-front so earlier ranges stay valid; shift the caret for edits ahead of it.
        for range in targets.sorted(by: { $0.location > $1.location }) {
            mutable.replaceCharacters(in: range, with: to)
            if range.location < newCaret { newCaret += (to as NSString).length - range.length }
        }
        let updated = mutable as String
        guard updated != text else { return nil }
        return (updated, max(0, min(newCaret, (updated as NSString).length)))
    }

    /// Aliases defined in the statement at `caret` whose full-name references should
    /// now be rewritten (`from action a` ⇒ rewrite `action.` to `a.`). Skips an
    /// alias whose token the caret is still on, so it doesn't fire mid-typing.
    public func pendingAliasRewrites(text: String, caret: Int) -> [SQLCompletionItem.Rename] {
        // A table used twice keeps its name valid in one place or the other, so which
        // alias a reference meant can't be told.
        let uses = tableUses(in: text, caret: caret).uses
        let counts = Dictionary(grouping: uses) { $0.name?.lowercased() }.mapValues(\.count)
        let aliases = Set(uses.compactMap { $0.alias?.lowercased() })
        return uses.compactMap { use in
            guard let table = use.name, counts[table.lowercased()] == 1,
                  // The name may also be what another table is called here.
                  !aliases.contains(table.lowercased()),
                  let alias = use.writtenAlias, caret != use.range.upperBound else { return nil }
            return SQLCompletionItem.Rename(from: table, to: alias)
        }
    }

    // MARK: Keyword pool

    /// Keywords every supported dialect understands.
    private static let commonKeywords: [String] = [
        "SELECT", "FROM", "WHERE", "JOIN", "LEFT JOIN", "RIGHT JOIN", "INNER JOIN",
        "GROUP BY", "ORDER BY", "LIMIT", "OFFSET", "INSERT INTO", "VALUES", "UPDATE",
        "SET", "DELETE FROM", "AND", "OR", "NOT", "NULL", "AS", "DISTINCT", "IN", "LIKE",
        "BETWEEN", "IS NULL", "IS NOT NULL", "ASC", "DESC", "HAVING", "UNION", "CASE",
        "WHEN", "THEN", "ELSE", "END", "EXISTS", "COUNT(", "SUM(", "AVG(", "MIN(",
        "MAX(", "COALESCE(", "CAST(", "NOW()",
    ]

    private var keywordPool: [String] { Self.commonKeywords + dialect.completionKeywords }

    /// Operators and scalar functions a WHERE predicate uses — the editor's keyword
    /// list minus clause-structure words (SELECT / FROM / GROUP BY / …) that make no
    /// sense inside a filter fragment.
    private static let filterKeywords: [String] = [
        "AND", "OR", "NOT", "IN", "LIKE", "BETWEEN", "IS NULL", "IS NOT NULL",
        "NULL", "TRUE", "FALSE", "EXISTS", "CASE", "WHEN", "THEN", "ELSE", "END",
        "LOWER(", "UPPER(", "LENGTH(", "COALESCE(", "CAST(", "ABS(", "ROUND(",
        "NOW()", "CURRENT_DATE",
    ]

    /// Filter keywords/functions as completion items (priority 1, behind columns).
    /// Adds `ILIKE` on dialects that have it (Postgres).
    private func filterKeywordPool(at position: Position) -> [(item: SQLCompletionItem, priority: Int)] {
        var keywords = Self.filterKeywords
        if dialect.completionKeywords.contains("ILIKE") { keywords.insert("ILIKE", at: 5) }
        return keywordItems(keywords, at: position, priority: 1)
    }

    // MARK: Statement context

    /// One table the statement uses.
    private struct Source {
        var table: TableInfo
        /// How its columns are written: the alias, or the table's own name.
        var qualifier: String
        var alias: String?
        /// Offset past the name and alias.
        var end: Int
        var select: Int?
    }

    private struct Context {
        var sources: [Source] = []
        /// `WITH` names, as tables without columns — what they return isn't known.
        var ctes: [TableInfo] = []
        /// `SELECT`s with a source whose columns aren't known.
        var incompleteSelects: Set<Int?> = []

        /// Each table once, however often it is used.
        var tables: [TableInfo] {
            var seen: Set<Int> = []
            return sources.map(\.table).filter { seen.insert($0.id).inserted }
        }
    }

    /// Every table the statement at `caret` uses, and its code.
    private func tableUses(in text: String, caret: Int) -> (uses: [SQLTableUse], code: [SQLCodeToken]) {
        let tokens = SQLTokens(text, syntax: dialect.syntax)
        let statements = SQLStatements.split(tokens)
        let range = SQLStatements.runIndex(at: caret, in: statements).map { statements[$0].range }
        let code = tokens.code(in: range)
        return (SQLTableUses.uses(of: code, in: tokens, reserved: reserved), code)
    }

    private func context(of text: String, caret: Int) -> Context {
        let (uses, code) = tableUses(in: text, caret: caret)
        var context = Context()
        for name in SQLTableUses.commonTables(of: code)
        where table(named: name) == nil && !context.ctes.contains(where: { $0.name.lowercased() == name.lowercased() }) {
            context.ctes.append(TableInfo(id: -1 - context.ctes.count, schema: "", name: name,
                                          columns: [], approximateRowCount: nil))
        }
        for use in uses {
            let info = use.name.flatMap { name in
                table(named: name, schema: use.schema)
                    ?? (use.schema == nil ? context.ctes.first { $0.name.lowercased() == name.lowercased() } : nil)
            }
            guard let info else {
                context.incompleteSelects.insert(use.select)
                continue
            }
            if info.columns.isEmpty { context.incompleteSelects.insert(use.select) }
            context.sources.append(Source(table: info, qualifier: use.writtenAlias ?? quoteIfNeeded(info.name),
                                          alias: use.alias, end: use.range.upperBound, select: use.select))
        }
        return context
    }

    // MARK: Candidates

    private static let tableContextKeywords: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE"]

    private func completionItems(at position: Position, context: Context,
                                 forced: Bool) -> (NSRange?, [SQLCompletionItem]) {
        let partial = position.partial
        let keyword = position.last?.keyword ?? ""
        // (candidate, priority) — lower priority sorts first within equal rank.
        var pool: [(item: SQLCompletionItem, priority: Int)] = []

        if position.last?.isSymbol(".") == true {
            // "1." is a decimal literal being typed, not a qualified reference.
            guard let (path, start) = position.qualifier, let name = path.last else { return (nil, []) }
            let schema = path.dropLast().last
            if schema == nil, let source = context.sources.first(where: { $0.alias?.lowercased() == name.lowercased() }) {
                // Qualifier is already an alias — its columns as-is.
                pool = source.table.columns.map { (columnItem($0), 0) }
            } else if let info = context.tables.first(where: {
                $0.name.lowercased() == name.lowercased()
                    && (schema == nil || $0.schema.lowercased() == schema?.lowercased())
            }) ?? table(named: name, schema: schema) {
                // Qualifier is a table name. If the query aliased that table, a bare
                // `table.col` is invalid SQL — rewrite it to `alias.col`, pulling the
                // `table.` prefix into the replaced range. Aliased twice, either could
                // be meant.
                let uses = context.sources.filter { $0.table.id == info.id }
                if uses.count == 1, uses[0].alias != nil {
                    let expanded = NSRange(location: start, length: position.range.upperBound - start)
                    // Return directly so an already-complete `object.id` still rewrites —
                    // the shared fully-typed guard would suppress it.
                    let q = partial.lowercased()
                    let columns = info.columns.filter {
                        q.isEmpty || $0.name.lowercased().contains(q) || Self.matchRank($0.name, query: q) != nil
                    }
                    return (expanded, columns.map { columnItem($0, qualifiedBy: uses[0].qualifier) })
                }
                pool = info.columns.map { (columnItem($0), 0) }
            } else if schema == nil, dialect.hasSchemaLayer, let tables = tablesBySchemaLower[name.lowercased()] {
                // In MySQL a "schema" is the database itself — no schema. prefix.
                pool = tables.map { (tableItem($0, detail: nil, qualified: false), 0) }
            } else {
                pool = contextColumnPool(context, fallbackToAll: true)
            }
        } else if keyword == "ON", !context.sources.isEmpty {
            // Right after a JOIN's ON: offer the foreign-key equality first, then the
            // columns of the referenced tables for a manual condition.
            pool = joinConditionPool(context, caret: position.range.location)
            pool += contextColumnPool(context, fallbackToAll: false, keysFirst: true)
        } else if keyword == "JOIN" {
            // After JOIN: tables that link to one already in the query rank first,
            // pre-written as a full `table alias ON …` snippet; the rest follow as
            // `table alias`.
            pool = joinTablePool(context)
            if dialect.hasSchemaLayer {
                pool += schemaNames.map { (schemaItem($0), 3) }
            }
        } else if Self.tableContextKeywords.contains(keyword) {
            pool = (allTables + context.ctes).map { (tableItem($0, detail: tableDetail($0)), 0) }
            if dialect.hasSchemaLayer {
                // Only a real schema layer is worth qualifying with.
                pool += schemaNames.map { (schemaItem($0), 1) }
            }
        } else {
            // Free position: don't pop up on every space — only with a prefix typed,
            // or when explicitly asked (⌃Space).
            guard !partial.isEmpty || forced else { return (nil, []) }
            pool = contextColumnPool(context, fallbackToAll: false)
            pool += (allTables + context.ctes).map { (tableItem($0, detail: tableDetail($0)), 2) }
            if !position.isQuoted {
                pool += keywordItems(keywordPool, at: position, priority: 3)
            }
            pool += globalColumnPool(excluding: context)
            // `SELECT` with the referenced tables known: offer to expand into the
            // full column list.
            if keyword == "SELECT", let select = position.last?.range.lowerBound,
               let expansion = allColumnsItem(context, select: select) {
                pool.insert((expansion, 0), at: 0)
            }
        }

        let query = partial.lowercased()
        // A fully typed name means the user is done — hide the popup so Return makes a
        // newline again instead of committing some cousin candidate. JOIN snippets are
        // exempt: their label is the table name but they insert a whole `alias ON …`.
        if !query.isEmpty,
           pool.contains(where: { $0.item.label.lowercased() == query && $0.item.kind != .join }) {
            return (nil, [])
        }
        return (nil, rankAndDedupe(pool, query: query))
    }

    /// Ranks `pool` against `query` (prefix < word-start < substring < fuzzy), breaks
    /// ties by the caller's priority then label, drops duplicate rows,
    /// and caps the list. Shared by the editor and the standalone filter so both
    /// surface and order candidates identically.
    private func rankAndDedupe(_ pool: [(item: SQLCompletionItem, priority: Int)],
                               query: String) -> [SQLCompletionItem] {
        var seen: Set<String> = []
        return pool
            .compactMap { entry -> (SQLCompletionItem, Int, Int)? in
                guard let rank = Self.matchRank(entry.item.label, query: query) else { return nil }
                return (entry.item, rank, entry.priority)
            }
            .sorted { ($0.1, $0.2, $0.0.label.lowercased()) < ($1.1, $1.2, $1.0.label.lowercased()) }
            .compactMap { entry in
                seen.insert([entry.0.label.lowercased(), entry.0.detail ?? "", entry.0.insert]
                    .joined(separator: "\u{1}")).inserted
                    ? entry.0 : nil
            }
            .prefix(50)
            .map { $0 }
    }

    /// Columns of the tables the statement references (priority 0), annotated with
    /// their type; falls back to every column when asked. `keysFirst` floats
    /// PK/FK/indexed columns above the rest (for ON/WHERE), and columns whose name
    /// appears in more than one referenced table are inserted alias-qualified.
    private func contextColumnPool(_ context: Context, fallbackToAll: Bool,
                                   keysFirst: Bool = false) -> [(item: SQLCompletionItem, priority: Int)] {
        if context.sources.isEmpty, fallbackToAll {
            return allTables.flatMap { $0.columns.map { (columnItem($0), 0) } }
        }
        var nameCounts: [String: Int] = [:]
        for source in context.sources {
            for column in source.table.columns { nameCounts[column.name.lowercased(), default: 0] += 1 }
        }
        return context.sources.flatMap { source in
            source.table.columns.map { column in
                let ambiguous = (nameCounts[column.name.lowercased()] ?? 0) > 1
                let item = columnItem(column, qualifiedBy: ambiguous ? source.qualifier : nil,
                                      showsQualifier: ambiguous)
                return (item, keysFirst && !column.isKey ? 1 : 0)
            }
        }
    }

    /// Columns of every *other* table (priority 4), annotated with their table.
    private func globalColumnPool(excluding context: Context) -> [(item: SQLCompletionItem, priority: Int)] {
        let excluded = Set(context.sources.map(\.table.id))
        return allTables
            .filter { !excluded.contains($0.id) }
            .flatMap { info in
                info.columns.map { (columnItem($0, owningTable: info.name), 4) }
            }
    }

    // MARK: Smart JOIN

    /// Foreign keys linking `candidate` to `existing`, both directions. Each is a
    /// relationship of its own — introspection leaves composite keys out — so they are
    /// alternatives, never one condition.
    private func joinLinks(_ candidate: TableInfo, _ existing: TableInfo) -> [(String, String)] {
        var links: [(String, String)] = []
        for column in candidate.columns {
            if let target = column.references, Self.isTarget(existing, of: target) {
                links.append((column.name, target.column))
            }
        }
        for column in existing.columns {
            if let target = column.references, Self.isTarget(candidate, of: target) {
                links.append((target.column, column.name))
            }
        }
        return links
    }

    private static func isTarget(_ table: TableInfo, of target: ForeignKeyTarget) -> Bool {
        target.table.lowercased() == table.name.lowercased()
            && (target.schema.isEmpty || table.schema.isEmpty
                || target.schema.lowercased() == table.schema.lowercased())
    }

    /// A short alias from the table's initials (`order_items` → `oi`), disambiguated
    /// against `used` by appending a number (`o`, `o2`, …) — also when the initials
    /// spell a keyword, as `order_note` does.
    private func tableAlias(for table: TableInfo, used: Set<String>) -> String {
        let parts = table.name.lowercased().split(whereSeparator: { $0 == "_" })
        var base = String(parts.compactMap(\.first))
        // `2fa_codes` has no initials that could start a name.
        if dialect.needsQuoting(base + "2") { base = "t" }
        var alias = base
        var suffix = 2
        while used.contains(alias) || dialect.needsQuoting(alias) {
            alias = "\(base)\(suffix)"
            suffix += 1
        }
        return alias
    }

    /// Tables offered after `JOIN`. FK-linked candidates come first, pre-written as a
    /// full `table alias ON …` snippet; the rest insert `table alias`.
    private func joinTablePool(_ context: Context) -> [(item: SQLCompletionItem, priority: Int)] {
        var pool: [(item: SQLCompletionItem, priority: Int)] = []
        let used = Set(context.sources.map { ($0.alias ?? $0.table.name).lowercased() })
        let inUse = Set(context.sources.map(\.table.id))
        for candidate in allTables + context.ctes {
            let alias = tableAlias(for: candidate, used: used)
            let table = tableReference(candidate)
            // Aliasing the table invalidates any `table.` already written — unless that
            // means an earlier use of the same table.
            let rename = alias == candidate.name.lowercased() || inUse.contains(candidate.id)
                ? nil : SQLCompletionItem.Rename(from: candidate.name, to: alias)
            var isLinked = false
            for existing in context.sources {
                for (column, other) in joinLinks(candidate, existing.table) {
                    isLinked = true
                    let condition = "\(alias).\(quoteIfNeeded(column)) = \(existing.qualifier).\(quoteIfNeeded(other))"
                    pool.append((SQLCompletionItem(insert: "\(table) \(alias) ON \(condition)", label: candidate.name,
                                                   detail: "\(alias) ON \(condition)", kind: .join,
                                                   renameQualifier: rename), 0))
                    // When the columns share their name, `USING (…)` is tidier.
                    if column.lowercased() == other.lowercased() {
                        let using = "\(alias) USING (\(quoteIfNeeded(column)))"
                        pool.append((SQLCompletionItem(insert: "\(table) \(using)", label: candidate.name,
                                                       detail: using, kind: .join, renameQualifier: rename), 0))
                    }
                }
            }
            guard !isLinked else { continue }
            pool.append((SQLCompletionItem(insert: "\(table) \(alias)", label: candidate.name,
                                           detail: tableDetail(candidate), kind: .table,
                                           renameQualifier: rename), 1))
        }
        return pool
    }

    /// After `ON`, the FK equalities between the just-joined table (the last one in
    /// front of the caret) and the tables before it.
    private func joinConditionPool(_ context: Context, caret: Int)
        -> [(item: SQLCompletionItem, priority: Int)] {
        let sources = context.sources.filter { $0.end <= caret }
        guard let joined = sources.last else { return [] }
        return sources.dropLast().flatMap { existing in
            joinLinks(joined.table, existing.table).map { column, other in
                let condition = "\(joined.qualifier).\(quoteIfNeeded(column)) = "
                    + "\(existing.qualifier).\(quoteIfNeeded(other))"
                return (SQLCompletionItem(insert: condition, label: condition,
                                          detail: "→ \(existing.table.name)", kind: .join), 0)
            }
        }
    }

    // MARK: Item builders

    /// Keywords as candidates; the rest of one already begun (`ORDER ` → `BY`) first.
    private func keywordItems(_ keywords: [String], at position: Position, priority: Int)
        -> [(item: SQLCompletionItem, priority: Int)] {
        keywords.compactMap { keyword in
            let words = keyword.components(separatedBy: " ")
            let written = stride(from: words.count - 1, to: 0, by: -1).first { count in
                position.before.suffix(count).map(\.keyword) == Array(words.prefix(count))
            } ?? 0
            return keywordItem(keyword, without: written, at: position)
                .map { ($0, written > 0 ? -1 : priority) }
        }
    }

    /// `keyword` without the words already `written` in front of the caret; nil when
    /// what is typed now doesn't go on with it.
    private func keywordItem(_ keyword: String, without written: Int, at position: Position) -> SQLCompletionItem? {
        let isFunction = keyword.hasSuffix("(") || keyword.hasSuffix(")")
        var text = keyword
        // Follow the case the user is typing: lowercase the keyword when they've typed
        // a lowercase prefix, otherwise keep the canonical uppercase.
        var sample = position.partial
        // `status is n` → `IS NULL` has only `null` left to write.
        if written > 0 {
            text = keyword.components(separatedBy: " ").dropFirst(written).joined(separator: " ")
            guard text.lowercased().hasPrefix(sample.lowercased()) else { return nil }
            if sample.isEmpty { sample = position.last?.name ?? "" }
        }
        if !sample.isEmpty && sample == sample.lowercased() { text = text.lowercased() }
        var caret = 0
        if position.isCall {
            if text.hasSuffix("()") { text.removeLast(2) } else if text.hasSuffix("(") { text.removeLast() }
        } else if text.hasSuffix("(") {
            // An open-paren function auto-closes with the caret inside: count() → count(|)
            text += ")"
            caret = 1
        }
        return SQLCompletionItem(insert: text, label: keyword, detail: nil,
                                 kind: isFunction ? .function : .keyword, caretOffset: caret)
    }

    /// Table annotation: its schema (only where schemas are a real layer) and an
    /// approximate row count when the driver reported one.
    private func tableDetail(_ info: TableInfo) -> String? {
        var parts: [String] = []
        if dialect.hasSchemaLayer, !info.schema.isEmpty { parts.append(info.schema) }
        if let count = info.approximateRowCount, count > 0 {
            parts.append("~\(Self.compactCount(count)) rows")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func compactCount(_ n: Int) -> String {
        switch n {
        case 999_500...: return String(format: "%.1fM", Double(n) / 1_000_000)
        case 1_000...: return String(format: "%.0fk", Double(n) / 1_000)
        default: return "\(n)"
        }
    }

    /// Expands `SELECT *` into the column list of the tables that `SELECT` reads,
    /// qualified when there are several. nil unless all their columns are known.
    private func allColumnsItem(_ context: Context, select: Int) -> SQLCompletionItem? {
        let sources = context.sources.filter { $0.select == select }
        guard !sources.isEmpty, !context.incompleteSelects.contains(select) else { return nil }
        let columns = sources.flatMap { source in
            source.table.columns.map {
                (sources.count > 1 ? source.qualifier + "." : "") + quoteIfNeeded($0.name)
            }
        }
        return SQLCompletionItem(insert: columns.joined(separator: ", "),
                                 label: "∗ all columns", detail: "\(columns.count) columns", kind: .column)
    }

    /// A table the way a query has to name it: outside the default schema a bare name
    /// isn't found.
    private func tableReference(_ info: TableInfo) -> String {
        guard dialect.hasSchemaLayer, !info.schema.isEmpty, !Self.isDefaultSchema(info.schema) else {
            return quoteIfNeeded(info.name)
        }
        return quoteIfNeeded(info.schema) + "." + quoteIfNeeded(info.name)
    }

    private func tableItem(_ info: TableInfo, detail: String?, qualified: Bool = true) -> SQLCompletionItem {
        SQLCompletionItem(insert: qualified ? tableReference(info) : quoteIfNeeded(info.name),
                          label: info.name, detail: detail, kind: .table)
    }

    /// A column row. `owningTable` (for other-table columns) leads the annotation;
    /// `qualifiedBy` inserts `alias.column` when the name is ambiguous. The
    /// annotation badges PK / FK→target / NOT NULL.
    private func columnItem(_ column: ColumnInfo, owningTable: String? = nil,
                            qualifiedBy alias: String? = nil,
                            showsQualifier: Bool = false) -> SQLCompletionItem {
        let insert = alias.map { "\($0).\(quoteIfNeeded(column.name))" } ?? quoteIfNeeded(column.name)
        return SQLCompletionItem(insert: insert, label: column.name,
                                 detail: (showsQualifier ? alias.map { "\($0) · " } ?? "" : "")
                                     + columnDetail(column, owningTable: owningTable),
                                 kind: .column)
    }

    private func columnDetail(_ column: ColumnInfo, owningTable: String?) -> String {
        // A column from another table: its table is the key fact — keep it short.
        if let owningTable { return "\(owningTable) · \(column.type)" }
        var parts: [String] = [column.type]
        if column.isPrimaryKey { parts.append("PK") }
        if let ref = column.references { parts.append("FK→\(ref.table)") }
        if !column.isNullable { parts.append("NOT NULL") }
        return parts.joined(separator: " · ")
    }

    private func schemaItem(_ name: String) -> SQLCompletionItem {
        SQLCompletionItem(insert: quoteIfNeeded(name), label: name, detail: nil, kind: .schema)
    }

    // MARK: Matching & quoting

    /// nil = no match; 0 = prefix, 1 = a word inside starts with it, 2 = substring,
    /// 3 = fuzzy (all query characters appear in order, e.g. `oid` → `order_id`).
    static func matchRank(_ candidate: String, query: String) -> Int? {
        guard !query.isEmpty else { return 0 }
        let lower = candidate.lowercased()
        if lower == query { return nil }   // already fully typed
        if lower.hasPrefix(query) { return 0 }
        if lower.split(whereSeparator: { $0 == "_" || $0 == " " }).dropFirst()
            .contains(where: { $0.hasPrefix(query) }) { return 1 }
        if lower.contains(query) { return 2 }
        return isSubsequence(query, of: lower) ? 3 : nil
    }

    /// Whether every character of `needle` occurs in `haystack` in order.
    static func isSubsequence(_ needle: String, of haystack: String) -> Bool {
        var index = needle.startIndex
        guard index != needle.endIndex else { return true }
        for character in haystack where character == needle[index] {
            index = needle.index(after: index)
            if index == needle.endIndex { return true }
        }
        return false
    }

    private func quoteIfNeeded(_ name: String) -> String { dialect.quoteIfNeeded(name) }
}
