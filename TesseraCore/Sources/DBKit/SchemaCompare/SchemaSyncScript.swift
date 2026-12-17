import Foundation

/// Writes the SQL that makes the target of a comparison match its source.
///
/// Meant to be read before it is run: whatever would throw data away (tables and columns
/// only the target has) is commented out, and what the engine can't do in place is said so
/// instead of guessed at.
public struct SchemaSyncScript {
    private let comparison: SchemaComparison
    private let objects: [SchemaComparison.Object]
    /// MySQL: the source's `SHOW CREATE TABLE`, by table name.
    private let createStatements: [String: String]
    private let engine: DatabaseKind

    // In the order they have to run.
    private var enumValues: [String] = []
    private var namespaces: [String] = []
    /// Ahead of the other drops: no key can go while one of these relies on it.
    private var foreignKeyDrops: [String] = []
    private var drops: [String] = []
    private var types: [String] = []
    private var tables: [String] = []
    private var columns: [String] = []
    private var keys: [String] = []
    private var foreignKeys: [String] = []
    private var views: [(name: String, query: String, sql: String)] = []
    private var removals: [(step: RemovalStep, table: SchemaDescription.ObjectName?, removal: Removal)] = []
    private var manual: [String] = []

    /// A statement the script leaves commented out: it drops something only the target has.
    public struct Removal: Sendable, Equatable {
        public var sql: String
        /// Rows go with it, as opposed to an index or a view, which can be made again.
        public var losesData: Bool
    }

    /// What has to go first: a table can't while a view reads it or a key points to it.
    private enum RemovalStep: Int { case view, foreignKey, table, key, generatedColumn, column, type }

    /// A finished script and what there is to know before running it.
    public struct Script: Sendable, Equatable {
        public var text: String
        /// What runs, apart from opening and closing the transaction.
        public var statementCount: Int
        public var removals: [Removal]
        public var isTransactional: Bool
        public var hasManualSteps: Bool
        /// Statements ahead of the transaction, as they can't be undone.
        public var leadingCount: Int
    }

    /// The source tables whose `SHOW CREATE TABLE` the script needs: MySQL can only
    /// redefine a column whole, so the definition has to come from the server.
    public static func tablesToPrint(for comparison: SchemaComparison, objects ids: Set<String>? = nil) -> [String] {
        guard comparison.source.engine.isMySQLFamily else { return [] }
        return comparison.objects.compactMap { object in
            guard ids?.contains(object.id) ?? true, object.change != .onlyInTarget,
                  case .table(let source?, _) = object.pair, !source.isView else { return nil }
            return source.name.name
        }
    }

    /// The script for all objects, or those in `objects`. The names are only for its heading.
    public static func text(for comparison: SchemaComparison, objects ids: Set<String>? = nil,
                            createStatements: [String: String] = [:], sourceName: String, targetName: String) -> String {
        script(for: comparison, objects: ids, createStatements: createStatements, sourceName: sourceName,
               targetName: targetName).text
    }

    public static func script(for comparison: SchemaComparison, objects ids: Set<String>? = nil,
                              createStatements: [String: String] = [:], sourceName: String, targetName: String) -> Script {
        var script = SchemaSyncScript(comparison, ids: ids, createStatements: createStatements)
        for object in script.objects { script.add(object) }
        script.releaseForeignKeys()
        script.warnOfTakenNames()
        script.orderRemovals()
        let text = script.assembled(sourceName: sourceName, targetName: targetName)
        let statements = SQLScript.statements(in: text, syntax: script.engine.dialect.syntax)
        let isTransactional = text.contains("\n\nBEGIN;\n\n")
        return Script(text: text, statementCount: statements.count - (isTransactional ? 2 : 0),
                      removals: script.removals.map(\.removal), isTransactional: isTransactional,
                      hasManualSteps: !script.manual.isEmpty, leadingCount: script.enumValues.count)
    }

    private init(_ comparison: SchemaComparison, ids: Set<String>?, createStatements: [String: String]) {
        self.comparison = comparison
        self.createStatements = createStatements
        objects = comparison.objects.filter { ids?.contains($0.id) ?? true }
        engine = comparison.target.engine
    }

    // MARK: Assembly

    private func assembled(sourceName: String, targetName: String) -> String {
        func oneLine(_ text: String) -> String { text.split(whereSeparator: \.isNewline).joined(separator: " ") }
        var parts = ["-- Makes \(oneLine(targetName)) match \(oneLine(sourceName)). Read it before running it on \(oneLine(targetName)).\n"
            + "-- Run executes the statement at the cursor; select all to run the whole script."]
        let body = [namespaces, types, foreignKeyDrops, drops, tables, columns, keys, foreignKeys, orderedViews()].flatMap { $0 }
        // An enum value can't be used in the transaction that added it.
        parts += enumValues
        // MySQL commits after every change of structure, so a transaction would only
        // pretend to protect.
        let isTransactional = engine == .postgres || engine == .sqlite
        if !body.isEmpty {
            parts += isTransactional ? ["BEGIN;"] + body + ["COMMIT;"] : body
        }
        if !manual.isEmpty {
            parts.append((["-- To be done by hand:"] + manual.map { Self.commented("- " + $0) }).joined(separator: "\n"))
        }
        if !removals.isEmpty {
            parts.append((["-- Only in \(oneLine(targetName)). Uncomment what should go, data included:"]
                + removals.map { Self.commented($0.removal.sql) }).joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n") + "\n"
    }

    private static func commented(_ sql: String) -> String {
        sql.split(separator: "\n", omittingEmptySubsequences: false).map { "-- " + $0 }.joined(separator: "\n")
    }

    /// A view after the views it reads.
    private func orderedViews() -> [String] {
        let syntax = engine.dialect.syntax
        let names = Set(views.map { $0.name.lowercased() })
        let reads = views.map { view in
            Set(SQLTokens(view.query, syntax: syntax).code().compactMap { $0.name?.lowercased() })
                .intersection(names).subtracting([view.name.lowercased()])
        }
        var done: Set<String> = [], result: [String] = [], left = Array(views.indices)
        while !left.isEmpty {
            let ready = left.filter { reads[$0].isSubset(of: done) }
            // Views reading each other exist nowhere; names that merely look like it do.
            let next = ready.isEmpty ? left : ready
            result += next.map { views[$0].sql }
            done.formUnion(next.map { views[$0].name.lowercased() })
            left.removeAll(where: next.contains)
        }
        return result
    }

    // MARK: Names

    private func quote(_ name: String) -> String { engine.dialect.quote(name) }
    private func quote(_ name: SchemaDescription.ObjectName) -> String {
        SchemaDDL.qualified(schema: name.schema, table: name.name, for: engine)
    }

    // MARK: Objects

    private mutating func add(_ object: SchemaComparison.Object) {
        if object.change == .onlyInSource, let schema = object.name.schema, !comparison.target.schemas.contains(schema) {
            let statement = "CREATE SCHEMA IF NOT EXISTS \(quote(schema));"
            if !namespaces.contains(statement) { namespaces.append(statement) }
        }
        switch object.pair {
        case .table(let source?, nil): create(source)
        case .table(nil, let target?): remove(target)
        case .table(let source?, let target?):
            if source.kind != target.kind {
                manual.append("\(quote(target.name)) is another kind of object in the source; replace it.")
            } else if source.isView {
                replaceView(source, target)
            } else {
                alter(source, target)
            }
        case .enumType(let source?, nil):
            types.append("CREATE TYPE \(quote(source.name)) AS ENUM (\(source.labels.map(literal).joined(separator: ", ")));")
        case .enumType(nil, let target?): remove("DROP TYPE \(quote(target.name));", .type)
        case .enumType(let source?, let target?): extend(source, target)
        case .sequence(let source?, nil): types.append("CREATE SEQUENCE \(quote(source.name)) \(source.definition);")
        case .sequence(nil, let target?): remove("DROP SEQUENCE \(quote(target.name));", .type)
        case .sequence(let source?, let target?):
            types.append("ALTER SEQUENCE \(quote(target.name)) \(source.definition);")
        case .table(nil, nil), .enumType(nil, nil), .sequence(nil, nil): break
        }
    }

    private func literal(_ text: String) -> String { engine.dialect.stringLiteral(text) }

    private mutating func remove(_ sql: String, _ step: RemovalStep, of table: SchemaDescription.ObjectName? = nil,
                                 losesData: Bool = false) {
        removals.append((step, table, Removal(sql: sql, losesData: losesData)))
    }

    private mutating func removeColumn(_ column: SchemaDescription.Column, of table: SchemaDescription.ObjectName) {
        let isGenerated = if case .generated = column.supply { true } else { false }
        remove("ALTER TABLE \(quote(table)) DROP COLUMN \(quote(column.name));", isGenerated ? .generatedColumn : .column,
               losesData: true)
    }

    private mutating func removeConstraint(_ constraint: SchemaDescription.Constraint, of table: SchemaDescription.ObjectName) {
        if constraint.kind != .foreignKey, makeWay(for: constraint.name, dropConstraint(constraint, from: table), of: table) { return }
        remove(dropConstraint(constraint, from: table), constraint.kind == .foreignKey ? .foreignKey : .key)
    }

    private mutating func removeIndex(_ index: SchemaDescription.Index, of table: SchemaDescription.ObjectName) {
        let drop = dropIndex(index, on: table)
        if !makeWay(for: index.name, drop, of: table) { remove(drop, .key) }
    }

    /// PostgreSQL gives a name in a table once, whether to a key, a check or an index. What
    /// only the target has therefore goes for good when the source has something else by it.
    private mutating func makeWay(for name: String?, _ drop: String, of table: SchemaDescription.ObjectName) -> Bool {
        guard engine == .postgres, let name, let source = comparison.source.tables.first(where: { $0.name == table }),
              source.constraints.contains(where: { $0.name == name }) || source.indexes.contains(where: { $0.name == name })
        else { return false }
        drops.append(drop)
        return true
    }

    /// Index names are given once per schema in PostgreSQL and SQLite, those of checks and
    /// foreign keys in MySQL. A table that only the target has keeps its own, which is in
    /// the way of the table it was once renamed to.
    private mutating func warnOfTakenNames() {
        func names(_ table: SchemaDescription.Table) -> [String] {
            let constraints = table.constraints.filter {
                engine.isMySQLFamily ? $0.kind == .foreignKey || engine == .mysql && $0.kind == .check
                    : engine == .postgres && [.primaryKey, .unique, .exclusion].contains($0.kind)
            }
            return constraints.compactMap(\.name) + (engine.isMySQLFamily ? [] : table.indexes.map(\.name))
        }
        let held = comparison.objects.filter { $0.change == .onlyInTarget }.compactMap { object in
            if case .table(nil, let table?) = object.pair, !table.isView { table } else { nil }
        }
        for table in held {
            for name in names(table) {
                let quoted = quote(name)
                let note = "-- Fails while \(quote(table.name)) has something named \(quoted).\n"
                let schema = table.name.schema.map(quote)
                func annotated(_ statements: [String]) -> [String] {
                    statements.map { sql in
                        let gives = ["INDEX \(quoted) ON", "ADD CONSTRAINT \(quoted)", "  CONSTRAINT \(quoted)",
                                     "TO \(quoted);"].contains(where: sql.contains)
                        return gives && schema.map(sql.contains) ?? true ? note + sql : sql
                    }
                }
                tables = annotated(tables)
                columns = annotated(columns)
                keys = annotated(keys)
                foreignKeys = annotated(foreignKeys)
            }
        }
    }

    /// Puts the removals in an order in which they can all be uncommented and run.
    private mutating func orderRemovals() {
        let entries = removals
        var result = entries.filter { $0.step != .view && $0.step != .table }
        let gone = entries.filter { $0.step == .table || $0.step == .view }.compactMap { entry in
            comparison.target.tables.first { $0.name == entry.table }.map { (entry, $0) }
        }
        let syntax = engine.dialect.syntax
        // What each waits for: the views that read it, the tables whose keys point to it.
        var waits: [[Int]] = gone.map { _, table in
            gone.indices.filter { other in
                let (_, candidate) = gone[other]
                guard candidate.name != table.name else { return false }
                if let query = candidate.query {
                    return SQLTokens(query, syntax: syntax).code().contains { $0.name?.lowercased() == table.name.name.lowercased() }
                }
                return candidate.constraints.contains {
                    SchemaComparison.reference($0, of: candidate, engine: engine)?.points(to: table.name) ?? false
                }
            }
        }
        var left = Array(gone.indices), ordered: [Int] = []
        while !left.isEmpty {
            var ready = left.filter { waits[$0].allSatisfy(ordered.contains) }
            if ready.isEmpty, engine != .sqlite {
                // Keys in a circle: the one on the first table in it has to go by itself.
                for index in left {
                    let table = gone[index].1
                    for constraint in table.constraints {
                        guard let reference = SchemaComparison.reference(constraint, of: table, engine: engine),
                              let other = left.first(where: { $0 != index && reference.points(to: gone[$0].1.name) }) else { continue }
                        result.append((.foreignKey, nil, Removal(sql: dropConstraint(constraint, from: table.name), losesData: false)))
                        waits[other].removeAll { $0 == index }
                    }
                    ready = left.filter { waits[$0].allSatisfy(ordered.contains) }
                    if !ready.isEmpty { break }
                }
            }
            if ready.isEmpty { ready = left }
            ordered += ready
            left.removeAll(where: ready.contains)
        }
        result += ordered.map { gone[$0].0 }
        removals = result.enumerated().sorted { ($0.element.step.rawValue, $0.offset) < ($1.element.step.rawValue, $1.offset) }
            .map(\.element)
    }

    /// A foreign key holds on to both its ends: PostgreSQL won't drop the key it points to,
    /// MySQL won't change the type of its columns. One that is there before and after steps
    /// aside meanwhile; with one that can't, the script says what it will fail on.
    private mutating func releaseForeignKeys() {
        guard engine != .sqlite else { return }
        let chosen = Set(objects.map(\.name))
        func target(_ reference: SchemaComparison.Reference) -> SchemaDescription.Table? {
            comparison.target.tables.first { $0.kind == .table && reference.points(to: $0.name) }
        }
        func after(_ table: SchemaDescription.Table) -> SchemaDescription.Table {
            guard chosen.contains(table.name) else { return table }
            return comparison.source.tables.first { $0.name == table.name } ?? table
        }
        func type(_ name: String, of table: SchemaDescription.Table) -> String? {
            guard let column = table.columns.first(where: { $0.name.lowercased() == name }) else { return nil }
            let isText = column.type.contains("char") || column.type.contains("text")
            return column.type + " " + (isText ? column.collation ?? table.collation ?? "" : "")
        }
        /// The statements that drop what makes the columns unique.
        func keyDrops(_ columns: [String], of table: SchemaDescription.Table) -> [String] {
            func isOnThem(_ definition: String) -> Bool {
                Set(SchemaComparison.columnNames(in: definition, engine: engine)) == Set(columns)
            }
            return table.constraints.filter { ($0.kind == .primaryKey || $0.kind == .unique) && isOnThem($0.definition) }
                .map { dropConstraint($0, from: table.name) }
                + table.indexes.filter { $0.qualifier == "UNIQUE" && isOnThem($0.body) }.map { dropIndex($0, on: table.name) }
        }
        /// Every key and index the columns come first in, which is what MySQL can look them up by.
        func lookups(_ columns: [String], of table: SchemaDescription.Table) -> Set<[String]> {
            let keys = table.constraints.filter { $0.kind == .primaryKey }.map(\.definition) + table.indexes.map(\.body)
            return Set(keys.map { SchemaComparison.columnNames(in: $0, engine: engine) }.filter { $0.starts(with: columns) })
        }
        for child in comparison.target.tables where child.kind == .table {
            for constraint in child.constraints {
                guard let reference = SchemaComparison.reference(constraint, of: child, engine: engine),
                      reference.columns.count == reference.targets.count, let parent = target(reference) else { continue }
                let ends = zip(reference.columns, reference.targets)
                let newChild = after(child), newParent = after(parent)
                let lostKeys = engine == .postgres ? keyDrops(reference.targets, of: parent).filter(drops.contains) : []
                let isRetyped = engine.isMySQLFamily && ends.contains {
                    type($0, of: child) != type($0, of: newChild) || type($1, of: parent) != type($1, of: newParent)
                } || engine.isMySQLFamily && !lookups(reference.targets, of: parent).isSubset(of: lookups(reference.targets, of: newParent))
                let drop = dropConstraint(constraint, from: child.name)
                guard isRetyped || !lostKeys.isEmpty, !foreignKeyDrops.contains(drop) else { continue }
                let fits = engine == .postgres ? !keyDrops(reference.targets, of: newParent).isEmpty
                    : ends.allSatisfy { type($0, of: newChild) == type($1, of: newParent) }
                if fits, !removals.contains(where: { $0.removal.sql == drop || $0.table == child.name && $0.step == .table }) {
                    foreignKeyDrops.append(drop)
                    foreignKeys.append(addConstraint(constraint, to: child.name))
                    continue
                }
                let note = "-- Fails while \(quote(child.name)) has the foreign key \(quote(constraint.name ?? "")).\n"
                func annotate(_ statements: inout [String], _ isHeld: (String) -> Bool) {
                    for index in statements.indices where isHeld(statements[index]) && !statements[index].contains(note) {
                        statements[index] = note + statements[index]
                    }
                }
                annotate(&drops, lostKeys.contains)
                if isRetyped {
                    let names = [child.name, parent.name].map { "ALTER TABLE \(quote($0))\n" }
                    annotate(&columns) { statement in names.contains { statement.contains($0) } }
                }
            }
        }
    }

    private mutating func remove(_ table: SchemaDescription.Table) {
        let word = switch table.kind {
        case .table: "TABLE"
        case .foreignTable: "FOREIGN TABLE"
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        }
        remove("DROP \(word) \(quote(table.name));", table.isView ? .view : .table, of: table.name, losesData: table.kind == .table)
    }

    private mutating func extend(_ source: SchemaDescription.EnumType, _ target: SchemaDescription.EnumType) {
        let kept = source.labels.filter(target.labels.contains)
        guard kept == target.labels else {
            manual.append("\(quote(target.name)) has values the source lacks, or has them in another order; "
                + "PostgreSQL can't remove or reorder them."
                + (source.labels.allSatisfy(target.labels.contains) ? ""
                    : " Until it has them all, the script fails where it uses a value the type lacks."))
            return
        }
        for (index, label) in source.labels.enumerated() where !target.labels.contains(label) {
            let place = index > 0 ? " AFTER \(literal(source.labels[index - 1]))"
                : target.labels.first.map { " BEFORE \(literal($0))" } ?? ""
            enumValues.append("ALTER TYPE \(quote(target.name)) ADD VALUE \(literal(label))\(place);")
        }
    }

    // MARK: Views

    /// `keepsColumns`: the view it replaces has the same columns, or the first of them.
    private mutating func createView(_ view: SchemaDescription.Table, replacing: Bool, keepsColumns: Bool = true) {
        let query = view.query ?? ""
        guard !query.isEmpty else {
            manual.append("The definition of the view \(quote(view.name)) can't be read with this login.")
            return
        }
        let name = quote(view.name)
        let settings = view.options.first { $0.kind == .settings }.map { " WITH (\($0.value))" } ?? ""
        let sql: String
        switch engine {
        case .sqlite:
            if let column = missingColumn(readBy: query) {
                manual.append("The view \(name) reads \(column), which has to be added first:\n\(view.createSQL ?? "");")
                return
            }
            sql = (replacing ? "DROP VIEW \(name);\n\n" : "") + (view.createSQL ?? "") + ";"
        case _ where view.kind == .materializedView:
            sql = (replacing ? "-- Loses the privileges granted on it. Fails, changing nothing, if another view reads it.\n"
                + "DROP MATERIALIZED VIEW \(name);\n\n" : "")
                + "CREATE MATERIALIZED VIEW \(name)\(settings) AS\n\(query);"
                // They went with the view.
                + view.indexes.map { "\n\n" + createIndex($0, on: view.name) }.joined()
        case .mysql, .mariadb:
            func option(_ kind: SchemaDescription.Option.Kind) -> String? { view.options.first { $0.kind == kind }?.value }
            let security = option(.viewSecurity)
            sql = (replacing && security == nil ? "-- From now on it reads its tables with the rights of whoever runs this.\n" : "")
                + "CREATE \(replacing ? "OR REPLACE " : "")\(security.map { $0 + " " } ?? "")VIEW \(name) AS\n\(query)"
                + "\(option(.checkOption).map { "\n" + $0 } ?? "");"
        case _ where replacing && !keepsColumns:
            sql = "-- Loses the privileges granted on it. Fails, changing nothing, if another view reads it.\n"
                + "DROP VIEW \(name);\n\nCREATE VIEW \(name)\(settings) AS\n\(query);"
        default:
            // Keeps the view's privileges, but adds columns only at the end.
            sql = "CREATE \(replacing ? "OR REPLACE " : "")VIEW \(name)\(settings) AS\n\(query);"
        }
        views.append((view.name.name, query, sql))
    }

    /// A column the query reads that a table lacks and can't be given in place. SQLite would
    /// take its name for a string, and keep it as one once any column is dropped.
    private func missingColumn(readBy query: String) -> String? {
        let names = Set(SQLCanonicalText.canonical(query))
        for object in comparison.objects {
            guard case .table(let source?, let target?) = object.pair, !source.isView, names.contains(target.name.name.lowercased()),
                  let column = Self.columnsMissingInSQLite(source, target).first(where: { names.contains($0.name.lowercased()) })
            else { continue }
            return "\(quote(target.name)).\(quote(column.name))"
        }
        return nil
    }

    private mutating func replaceView(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        var replacement = source
        replacement.name = target.name
        let isSameQuery = SQLCanonicalText.isSame(source.query, target.query, engine: engine)
        if isSameQuery, source.options == target.options {
            changeIndexes(source, target)
        } else {
            let isPrefix = target.columns.count <= source.columns.count && zip(source.columns, target.columns).allSatisfy {
                $0.name == $1.name && $0.type == $1.type && $0.collation == $1.collation
            }
            createView(replacement, replacing: true, keepsColumns: isPrefix)
        }
    }

    // MARK: New tables

    private mutating func create(_ table: SchemaDescription.Table) {
        let name = quote(table.name)
        switch table.kind {
        case .view, .materializedView: return createView(table, replacing: false)
        case .foreignTable:
            manual.append("Create the foreign table \(name); its server isn't compared.")
            return
        case .table: break
        }
        switch engine {
        case .postgres:
            let definitions = table.columns.map(postgresDefinition) + table.constraints.filter { $0.kind != .foreignKey }.map {
                "CONSTRAINT \(quote($0.name ?? "")) \($0.definition)"
            }
            let partitioning = table.options.first { $0.kind == .partitioning }.map { " PARTITION BY \($0.value)" } ?? ""
            let body = definitions.isEmpty ? "()" : "(\n    \(definitions.joined(separator: ",\n    "))\n)"
            tables.append("CREATE TABLE \(name) \(body)\(partitioning);")
            if !partitioning.isEmpty { manual.append("\(name) is partitioned; create its partitions.") }
        case .mysql, .mariadb:
            guard let statement = createStatements[table.name.name] else {
                manual.append("Create the table \(name); its definition could not be read.")
                return
            }
            tables.append(Self.withoutForeignKeys(statement) + ";")
        case .sqlite:
            tables.append((table.createSQL ?? "") + ";")
        case .redis: return
        }
        // MySQL and SQLite create indexes and SQLite the keys along with the table.
        if engine == .postgres { keys += table.indexes.map { createIndex($0, on: table.name) } }
        if engine == .sqlite { keys += table.indexes.map { createIndex($0, on: table.name) }; return }
        for constraint in table.constraints where constraint.kind == .foreignKey {
            foreignKeys.append(addConstraint(constraint, to: table.name))
        }
    }

    /// Foreign keys are added once every table is there, and the counter starts anew.
    static func withoutForeignKeys(_ createTable: String) -> String {
        var lines = createTable.components(separatedBy: "\n")
        lines.removeAll { line in
            let code = SQLTokens(line, syntax: .mysql).code()
            return code.count > 2 && code[0].isWord("CONSTRAINT") && code[2].isWord("FOREIGN")
        }
        if let last = lines.lastIndex(where: { $0.hasPrefix(")") }), last > 0, lines[last - 1].hasSuffix(",") {
            lines[last - 1].removeLast()
        }
        if let last = lines.lastIndex(where: { $0.hasPrefix(")") }) {
            lines[last] = lines[last].replacingOccurrences(of: " AUTO_INCREMENT=[0-9]+", with: "", options: .regularExpression)
        }
        return lines.joined(separator: "\n")
    }

    private func postgresDefinition(_ column: SchemaDescription.Column) -> String {
        var parts = [quote(column.name)]
        switch (column.supply, column.type) {
        case (.serial, "integer"): parts.append("serial")
        case (.serial, "bigint"): parts.append("bigserial")
        case (.serial, "smallint"): parts.append("smallserial")
        default: parts.append(column.type)
        }
        if let collation = column.collation { parts.append("COLLATE \(collation)") }
        switch column.supply {
        case .identity(let always): parts.append("GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY")
        case .generated(let expression, let isStored):
            parts.append("GENERATED ALWAYS AS (\(expression))\(isStored ? " STORED" : "")")
        default: break
        }
        if let defaultValue = column.defaultValue { parts.append("DEFAULT \(defaultValue)") }
        if !column.isNullable { parts.append("NOT NULL") }
        return parts.joined(separator: " ")
    }

    private func createIndex(_ index: SchemaDescription.Index, on table: SchemaDescription.ObjectName) -> String {
        "CREATE \(index.qualifier.isEmpty ? "" : index.qualifier + " ")INDEX \(quote(index.name)) ON \(quote(table)) \(index.body);"
    }

    private func dropIndex(_ index: SchemaDescription.Index, on table: SchemaDescription.ObjectName) -> String {
        SchemaDDL.dropIndex(name: index.name, schema: table.schema, table: table.name, for: engine)
    }

    private func addConstraint(_ constraint: SchemaDescription.Constraint, to table: SchemaDescription.ObjectName) -> String {
        "ALTER TABLE \(quote(table)) ADD \(constraint.name.map { "CONSTRAINT \(quote($0)) " } ?? "")\(constraint.definition);"
    }

    private func dropConstraint(_ constraint: SchemaDescription.Constraint, from table: SchemaDescription.ObjectName) -> String {
        "ALTER TABLE \(quote(table)) \(dropClause(constraint));"
    }

    private func dropClause(_ constraint: SchemaDescription.Constraint) -> String {
        switch (engine.isMySQLFamily, constraint.kind) {
        case (true, .primaryKey): "DROP PRIMARY KEY"
        case (true, .foreignKey): "DROP FOREIGN KEY \(quote(constraint.name ?? ""))"
        default: "DROP CONSTRAINT \(quote(constraint.name ?? ""))"
        }
    }

    // MARK: Changed tables

    private mutating func alter(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        switch engine {
        case .postgres: alterPostgres(source, target)
        case .mysql, .mariadb: alterMySQL(source, target)
        case .sqlite: alterSQLite(source, target)
        case .redis: break
        }
    }

    /// `missing`: the columns the table has to do without for now, in lower case. SQLite
    /// would take such a name for a string and index that. Returns the indexes left out.
    @discardableResult
    private mutating func changeIndexes(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table,
                                        missing: Set<String> = []) -> [SchemaDescription.Index] {
        var leftOut: [SchemaDescription.Index] = []
        for (left, right) in SchemaComparison.pairedIndexes(source, target, engine: engine) {
            if let left, !missing.isEmpty, left != right, !missing.isDisjoint(with: SQLCanonicalText.canonical(left.body)) {
                leftOut.append(left)
                continue
            }
            switch (left, right) {
            case (let left?, nil): keys.append(createIndex(left, on: target.name))
            case (nil, let right?): removeIndex(right, of: target.name)
            case (let left?, let right?):
                let isSame = SQLCanonicalText.isSame(left.definition, right.definition, engine: engine)
                if isSame, left.name == right.name { continue }
                if isSame, engine == .postgres, !Self.hasName(left.name, target) {
                    let old = quote(SchemaDescription.ObjectName(schema: target.name.schema, name: right.name))
                    drops.append("ALTER INDEX \(old) RENAME TO \(quote(left.name));")
                } else {
                    drops.append(dropIndex(right, on: target.name))
                    keys.append(createIndex(left, on: target.name))
                }
            case (nil, nil): break
            }
        }
        return leftOut
    }

    /// Whether a key, check or index of the table bears the name now, so that nothing can be
    /// renamed to it.
    private static func hasName(_ name: String, _ table: SchemaDescription.Table) -> Bool {
        table.indexes.contains { $0.name == name } || table.constraints.contains { $0.name == name }
    }

    private func isSameText(_ left: SchemaDescription.Constraint, _ right: SchemaDescription.Constraint) -> Bool {
        SQLCanonicalText.isSame(left.definition, right.definition, engine: engine)
    }

    /// Whether the column is to allow NULL but can't as long as the primary key, which only
    /// the target has, stays.
    private mutating func isHeldByKey(_ left: SchemaDescription.Column, _ right: SchemaDescription.Column,
                                      of source: SchemaDescription.Table, _ target: SchemaDescription.Table) -> Bool {
        guard left.isNullable, !right.isNullable, !source.constraints.contains(where: { $0.kind == .primaryKey }),
              let key = target.constraints.first(where: { $0.kind == .primaryKey }),
              SchemaComparison.columnNames(in: key.definition, engine: engine).contains(right.name.lowercased()) else { return false }
        manual.append("\(quote(target.name)).\(quote(right.name)) can't change to \(left.summary) while it is in the primary key.")
        return true
    }

    private mutating func alterPostgres(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        let table = "ALTER TABLE \(quote(target.name))"
        for (left, right) in SchemaComparison.pairedColumns(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil):
                columns.append(Self.warning(forNew: left) + "\(table) ADD COLUMN \(postgresDefinition(left));")
            case (nil, let right?): removeColumn(right, of: target.name)
            case (let left?, let right?): changePostgresColumn(left, right, of: source, target)
            case (nil, nil): break
            }
        }
        for (left, right) in SchemaComparison.pairedConstraints(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil): append(left, to: target.name)
            case (nil, let right?): removeConstraint(right, of: target.name)
            case (let left?, let right?):
                if left.name == right.name, isSameText(left, right) { continue }
                if isSameText(left, right), !Self.hasName(left.name ?? "", target) {
                    drops.append("\(table) RENAME CONSTRAINT \(quote(right.name ?? "")) TO \(quote(left.name ?? ""));")
                } else {
                    let drop = dropConstraint(right, from: target.name)
                    if right.kind == .foreignKey { foreignKeyDrops.append(drop) } else { drops.append(drop) }
                    append(left, to: target.name)
                }
            case (nil, nil): break
            }
        }
        changeIndexes(source, target)
        if source.options != target.options {
            manual.append("\(quote(target.name)) is partitioned differently; PostgreSQL can't change that in place.")
        }
    }

    private mutating func append(_ constraint: SchemaDescription.Constraint, to table: SchemaDescription.ObjectName) {
        if constraint.kind == .foreignKey {
            foreignKeys.append(addConstraint(constraint, to: table))
        } else {
            keys.append(addConstraint(constraint, to: table))
        }
    }

    private static func warning(forNew column: SchemaDescription.Column) -> String {
        !column.isNullable && column.defaultValue == nil && column.supply == nil
            ? "-- Needs a default if the table has rows.\n" : ""
    }

    private mutating func changePostgresColumn(_ left: SchemaDescription.Column, _ right: SchemaDescription.Column,
                                               of source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        let facets = SchemaComparison.facets(left, right, in: (source, target), engine: engine)
        guard !facets.isEmpty, !isHeldByKey(left, right, of: source, target) else { return }
        let column = "ALTER TABLE \(quote(target.name)) ALTER COLUMN \(quote(right.name))"
        var supplied: [String] = []
        if facets.contains(.supply) {
            switch (left.supply, right.supply) {
            case (.identity(let always), nil):
                supplied.append("-- Counts from 1; move it past the values already there.\n"
                    + "\(column) ADD GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY;")
            case (nil, .identity): supplied.append("\(column) DROP IDENTITY;")
            case (.identity(let always), .identity):
                supplied.append("\(column) SET GENERATED \(always ? "ALWAYS" : "BY DEFAULT");")
            default:
                manual.append("\(quote(target.name)).\(quote(right.name)) is \(right.summary), in the source \(left.summary).")
                return
            }
        }
        let changesType = facets.contains(.type) || facets.contains(.collation)
        // The old default may not fit the new type, and an identity allows none.
        let dropsDefault = right.defaultValue != nil
            && (changesType || left.defaultValue == nil)
        if dropsDefault { columns.append("\(column) DROP DEFAULT;") }
        if changesType {
            columns.append("-- Fails, changing nothing, if a value doesn't fit or a view or generated column reads it.\n"
                + "\(column) TYPE \(left.type)\(left.collation.map { " COLLATE \($0)" } ?? "");")
        }
        if let defaultValue = left.defaultValue, dropsDefault || facets.contains(.defaultValue) {
            columns.append("\(column) SET DEFAULT \(defaultValue);")
        }
        if facets.contains(.nullability) {
            columns.append(left.isNullable ? "\(column) DROP NOT NULL;"
                : "-- Fails while the column holds a NULL.\n\(column) SET NOT NULL;")
        }
        columns += supplied
    }

    /// One statement for the whole table: a new AUTO_INCREMENT column needs its key, and
    /// an index a foreign key relies on its replacement, at the same moment.
    private mutating func alterMySQL(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        var clauses: [String] = [], warnings: [String] = []
        let name = quote(target.name)
        let created = createStatements[source.name.name]
        func definition(_ column: SchemaDescription.Column) -> String? {
            created.flatMap { MySQLColumnDefinition(createTable: $0, column: column.name, syntax: .mysql) }?.modified()
        }
        let convertsText = source.collation != target.collation
        if let collation = source.collation, convertsText {
            let charset = collation.split(separator: "_").first.map(String.init) ?? collation
            columns.append("-- Rewrites the text of every column in the new character set.\n"
                + "ALTER TABLE \(name) CONVERT TO CHARACTER SET \(charset) COLLATE \(collation);")
        }
        for (left, right) in SchemaComparison.pairedColumns(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil):
                guard let definition = definition(left) else {
                    manual.append("Add the column \(name).\(quote(left.name)): \(left.summary)")
                    continue
                }
                if !left.isNullable, left.defaultValue == nil, left.supply == nil {
                    warnings.append("-- Rows already there get an empty \(left.name).")
                }
                clauses.append("ADD COLUMN \(quote(left.name)) \(definition)")
            case (nil, let right?): removeColumn(right, of: target.name)
            case (let left?, let right?):
                let facets = SchemaComparison.facets(left, right, in: (source, target), engine: engine)
                // Converting the table took the columns with a collation of their own along.
                guard !facets.isEmpty || convertsText && left.collation != nil,
                      !isHeldByKey(left, right, of: source, target) else { continue }
                guard let definition = definition(left) else {
                    manual.append("Change the column \(name).\(quote(right.name)) to \(left.summary)")
                    continue
                }
                if facets.contains(.type) {
                    warnings.append("-- Outside strict mode, values that don't fit the new type of \(right.name) are cut.")
                }
                clauses.append("MODIFY COLUMN \(quote(right.name)) \(definition)")
            case (nil, nil): break
            }
        }
        for (left, right) in SchemaComparison.pairedConstraints(source, target, engine: engine) {
            let isSame = left.flatMap { left in right.map { isSameText(left, $0) && left.name == $0.name } } ?? false
            if isSame { continue }
            if let right {
                if left == nil {
                    removeConstraint(right, of: target.name)
                } else if right.kind == .foreignKey {
                    foreignKeyDrops.append(dropConstraint(right, from: target.name))
                } else {
                    clauses.append(dropClause(right))
                }
            }
            if let left {
                if left.kind == .foreignKey {
                    foreignKeys.append(addConstraint(left, to: target.name))
                } else {
                    clauses.append("ADD \(left.name.map { "CONSTRAINT \(quote($0)) " } ?? "")\(left.definition)")
                }
            }
        }
        for (left, right) in SchemaComparison.pairedIndexes(source, target, engine: engine) where left != right {
            if let left, let right, left.name == right.name,
               SQLCanonicalText.isSame(left.definition, right.definition, engine: engine) { continue }
            if let right {
                guard left != nil else {
                    removeIndex(right, of: target.name)
                    continue
                }
                clauses.append("DROP INDEX \(quote(right.name))")
            }
            if let left {
                clauses.append("ADD \(left.qualifier.isEmpty ? "" : left.qualifier + " ")INDEX \(quote(left.name)) \(left.body)")
            }
        }
        if let storage = source.options.first(where: { $0.kind == .storageEngine }), !target.options.contains(storage) {
            clauses.append("ENGINE=\(storage.value)")
        }
        if !clauses.isEmpty {
            columns.append((warnings + ["ALTER TABLE \(name)\n    \(clauses.joined(separator: ",\n    "));"]).joined(separator: "\n"))
        }
    }

    /// Whether a table that has rows takes the column: they all get its default, which
    /// therefore has to be a constant, and one no foreign key could object to.
    private static func canAddToSQLiteRows(_ column: SchemaDescription.Column, item: String) -> Bool {
        var value = SQLTokens(column.defaultValue ?? "NULL", syntax: .sqlite).code()
        if let sign = value.first, sign.isSymbol("-") || sign.isSymbol("+") { value.removeFirst() }
        let isBlob = value.count == 2 && value[0].isWord("X") && value[1].kind == .string
        guard value.count == 1 || isBlob,
              !value[0].isWord("CURRENT_TIMESTAMP", "CURRENT_DATE", "CURRENT_TIME") else { return false }
        if value[0].isWord("NULL") { return column.isNullable }
        return !SQLTokens(item, syntax: .sqlite).code().contains { $0.isWord("REFERENCES") }
    }

    /// The source's columns that the target lacks and `ADD COLUMN` can't give it.
    private static func columnsMissingInSQLite(_ source: SchemaDescription.Table,
                                               _ target: SchemaDescription.Table) -> [SchemaDescription.Column] {
        let text = source.createSQL.flatMap { CreateTableText($0, syntax: .sqlite) }
        return SchemaComparison.pairedColumns(source, target, engine: .sqlite).compactMap { new, old in
            guard let new, old == nil else { return nil }
            let isKey = source.constraints.contains {
                ($0.kind == .unique || $0.kind == .primaryKey)
                    && SQLCanonicalText.canonical($0.definition).contains(new.name.lowercased())
            }
            let isStored = if case .generated(_, true) = new.supply { true } else { false }
            guard !isKey, !isStored, let item = text?.item(forColumn: new.name) else { return new }
            return canAddToSQLiteRows(new, item: item.text) ? nil : new
        }
    }

    /// Whether nothing else in the table mentions the column, its own checks and reference
    /// aside. An index on it goes before it does.
    private static func canDropFromSQLite(_ column: SchemaDescription.Column, of table: SchemaDescription.Table) -> Bool {
        let name = column.name.lowercased()
        let isKey = table.constraints.contains {
            ($0.kind == .unique || $0.kind == .primaryKey) && SQLCanonicalText.canonical($0.definition).contains(name)
        }
        guard !isKey, let items = table.createSQL.flatMap({ CreateTableText($0, syntax: .sqlite) })?.items else { return false }
        return !items.contains { $0.column?.lowercased() != name && SQLCanonicalText.canonical($0.text).contains(name) }
    }

    /// SQLite adds and drops columns and nothing else.
    private mutating func alterSQLite(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        let name = quote(target.name)
        let text = source.createSQL.flatMap { CreateTableText($0, syntax: .sqlite) }
        var added: [String] = []
        var left: [String] = []
        let missing = Set(Self.columnsMissingInSQLite(source, target).map { $0.name.lowercased() })
        let leftOut = changeIndexes(source, target, missing: missing)
        // An index that stays as it is holds on to its columns.
        let held = Set(target.indexes.filter { old in leftOut.contains { $0.name == old.name } }
            .flatMap { SQLCanonicalText.canonical($0.body) })
        for (new, old) in SchemaComparison.pairedColumns(source, target, engine: engine) {
            switch (new, old) {
            case (let new?, nil):
                if let item = text?.item(forColumn: new.name), !missing.contains(new.name.lowercased()) {
                    added.append(item.text)
                    columns.append("ALTER TABLE \(name) ADD COLUMN \(item.text);")
                } else {
                    left.append("new column \(new.name): \(new.summary)")
                }
            case (nil, let old?):
                if Self.canDropFromSQLite(old, of: target), !held.contains(old.name.lowercased()) {
                    removeColumn(old, of: target.name)
                } else {
                    left.append("remove column \(old.name): \(old.summary)")
                }
            case (let new?, let old?):
                guard !SchemaComparison.facets(new, old, in: (source, target), engine: engine).isEmpty else { continue }
                left.append("column \(old.name): \(old.summary) to \(new.summary)")
            case (nil, nil): break
            }
        }
        // What a new column says about itself came along with it.
        let addedCode = added.map { SQLCanonicalText.canonical($0) }
        for (new, old) in SchemaComparison.pairedConstraints(source, target, engine: engine) {
            if let new, old == nil {
                let code = SQLCanonicalText.canonical(new.definition)
                let isInline = addedCode.contains { item in
                    switch new.kind {
                    case .check: item.joined(separator: " ").contains(code.joined(separator: " "))
                    case .foreignKey: item.contains("references") && code.count > 3 && code[3] == item.first && code[4] == ")"
                    default: false
                    }
                }
                if !isInline { left.append("add \(new.definition)") }
            } else if let old, new == nil {
                left.append("remove \(old.definition)")
            } else if let new, let old, !SQLCanonicalText.isSame(new.definition, old.definition, engine: engine) {
                left.append("\(old.definition) to \(new.definition)")
            }
        }
        if source.options != target.options {
            left.append("table options \(target.options.first?.value ?? "none") to \(source.options.first?.value ?? "none")")
        }
        if source.query != nil || target.query != nil,
           !SQLCanonicalText.isSame(source.query, target.query, engine: engine) {
            left.append("the virtual table itself")
        }
        left += leftOut.map { "index \($0.name): \($0.definition)" }
        if !left.isEmpty {
            manual.append("SQLite can't change these in place, so \(name) has to be rebuilt:\n"
                + left.map { "    " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n"))
        }
    }

    // MARK: What becomes of each difference

    /// What the script does about one difference.
    public struct Effect: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable {
            case runs
            /// Drops something only the target has, so it is there but commented out.
            case commentedOut(losesData: Bool)
            /// The engine can't do it in place.
            case byHand
        }

        /// The gist of the statement; empty when it is done by hand.
        public var summary: String
        public var outcome: Outcome
    }

    /// The effect on each item of `object`, by the item's id. Read off the statements
    /// themselves, so it can't promise anything the script doesn't do.
    public static func effects(on object: SchemaComparison.Object, in comparison: SchemaComparison,
                               createStatements: [String: String] = [:]) -> [String: Effect] {
        var script = SchemaSyncScript(comparison, ids: [object.id], createStatements: createStatements)
        script.add(object)
        return Dictionary(object.items.map { ($0.id, script.effect(of: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// Whether the script leaves it to the user to create `object`, which the target lacks.
    public static func isCreatedByHand(_ object: SchemaComparison.Object, in comparison: SchemaComparison,
                                       createStatements: [String: String] = [:]) -> Bool {
        guard object.change == .onlyInSource else { return false }
        var script = SchemaSyncScript(comparison, ids: [object.id], createStatements: createStatements)
        script.add(object)
        return script.tables.isEmpty && script.views.isEmpty && script.types.isEmpty
            && (object.kind != .table || !script.isWaitingForDefinitions)
    }

    private func effect(of item: SchemaComparison.Item) -> Effect {
        let live = [enumValues, types, foreignKeyDrops, drops, columns, keys, foreignKeys, views.map(\.sql)].flatMap { $0 }
        func runs(_ summary: String) -> Effect { Effect(summary: summary, outcome: .runs) }
        let byHand = Effect(summary: "", outcome: .byHand)
        let name = quote(item.name)
        if item.kind == .index, let view = views.first, view.sql.contains("DROP MATERIALIZED VIEW") {
            // Goes with the view, and whatever the source has is made along with the new one.
            return runs(Self.summary(item.change == .onlyInTarget ? "DROP" : "CREATE", item))
        }
        if item.change == .onlyInTarget {
            let clause = item.kind == .column ? "DROP COLUMN \(name)" : item.kind == .primaryKey && engine.isMySQLFamily ? "DROP PRIMARY KEY" : name
            if item.kind != .column, drops.contains(where: { $0.contains(name) }) { return runs(Self.summary("DROP", item)) }
            guard let removal = removals.lazy.map(\.removal).first(where: { $0.sql.contains(clause) }) else { return byHand }
            return Effect(summary: Self.summary("DROP", item), outcome: .commentedOut(losesData: removal.losesData))
        }
        if engine == .sqlite, item.change == .onlyInSource, let source = item.source, item.kind == .foreignKey || item.kind == .check {
            // A new column brings along what it says about itself.
            let line = source.split(whereSeparator: \.isNewline).joined(separator: " ")
            return manual.contains { $0.contains("add \(line)") } ? byHand : runs(Self.summary("ADD", item))
        }
        switch item.kind {
        case .column:
            if item.change == .onlyInSource {
                let isAdded = live.contains { $0.contains("ADD COLUMN \(name)") }
                    || engine == .sqlite && live.contains { $0.contains("ADD COLUMN") && $0.localizedCaseInsensitiveContains(item.name) }
                return isAdded || isWaitingForDefinitions ? runs("ADD COLUMN \(item.name)") : byHand
            }
            if manual.contains(where: { $0.contains(".\(name) can't change to") }) { return byHand }
            if engine.isMySQLFamily {
                return isWaitingForDefinitions || live.contains { $0.localizedCaseInsensitiveContains("MODIFY COLUMN \(name)") || $0.contains("CONVERT TO") }
                    ? runs("MODIFY COLUMN \(item.name)") : byHand
            }
            let clause = "ALTER COLUMN \(name) "
            let changes = live.compactMap { sql in
                sql.range(of: clause).map { String(sql[$0.upperBound...].prefix { $0 != ";" }) }
            }
            return changes.isEmpty ? byHand : runs("ALTER COLUMN \(item.name) " + changes.joined(separator: ", "))
        case .index, .primaryKey, .foreignKey, .unique, .check, .exclusion:
            guard live.contains(where: { item.name.isEmpty ? item.source.map($0.contains) ?? false : $0.contains(name) }) else { return byHand }
            if item.change == .onlyInSource { return runs(Self.summary(item.kind == .index ? "CREATE" : "ADD", item)) }
            if item.isRenamed, live.contains(where: { $0.contains("RENAME ") && $0.contains(name) }) { return runs("RENAME TO \(item.name)") }
            return runs(Self.summary("DROP", item) + ", " + Self.summary(item.kind == .index ? "CREATE" : "ADD", item))
        case .definition, .settings:
            if let view = views.first { return runs(view.sql.contains("OR REPLACE") ? "CREATE OR REPLACE VIEW" : "DROP VIEW, CREATE VIEW") }
            let values = enumValues.compactMap { sql in
                sql.range(of: "ADD VALUE ").map { String(sql[$0.lowerBound...].prefix { $0 != ";" }) }
            }
            if !values.isEmpty { return runs(values.joined(separator: ", ")) }
            return types.isEmpty ? byHand : runs("ALTER SEQUENCE")
        case .storageEngine:
            return live.contains { $0.contains("ENGINE=") } ? runs("ENGINE=\(item.source ?? "")") : byHand
        case .collation:
            return live.contains { $0.contains("CONVERT TO") } ? runs("CONVERT TO CHARACTER SET") : byHand
        case .partitioning, .kind:
            return byHand
        }
    }

    /// MySQL's definitions haven't been read yet, without which no column can be written.
    private var isWaitingForDefinitions: Bool { engine.isMySQLFamily && createStatements.isEmpty }

    private static func summary(_ verb: String, _ item: SchemaComparison.Item) -> String {
        let what = switch item.kind {
        case .column: "COLUMN"
        case .index: "INDEX"
        case .primaryKey: "PRIMARY KEY"
        case .foreignKey: "FOREIGN KEY"
        default: "CONSTRAINT"
        }
        return "\(verb) \(what)" + (item.kind == .primaryKey || item.name.isEmpty ? "" : " \(item.name)")
    }
}
