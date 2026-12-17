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
    private var removals: [String] = []
    private var manual: [String] = []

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
        var script = SchemaSyncScript(comparison, ids: ids, createStatements: createStatements)
        for object in script.objects { script.add(object) }
        return script.assembled(sourceName: sourceName, targetName: targetName)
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
                + removals.map(Self.commented)).joined(separator: "\n"))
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
        case .enumType(nil, let target?): removals.append("DROP TYPE \(quote(target.name));")
        case .enumType(let source?, let target?): extend(source, target)
        case .sequence(let source?, nil): types.append("CREATE SEQUENCE \(quote(source.name)) \(source.definition);")
        case .sequence(nil, let target?): removals.append("DROP SEQUENCE \(quote(target.name));")
        case .sequence(let source?, let target?):
            types.append("ALTER SEQUENCE \(quote(target.name)) \(source.definition);")
        case .table(nil, nil), .enumType(nil, nil), .sequence(nil, nil): break
        }
    }

    private func literal(_ text: String) -> String { engine.dialect.stringLiteral(text) }

    private mutating func remove(_ table: SchemaDescription.Table) {
        let word = switch table.kind {
        case .table: "TABLE"
        case .foreignTable: "FOREIGN TABLE"
        case .view: "VIEW"
        case .materializedView: "MATERIALIZED VIEW"
        }
        removals.append("DROP \(word) \(quote(table.name));")
    }

    private mutating func extend(_ source: SchemaDescription.EnumType, _ target: SchemaDescription.EnumType) {
        let kept = source.labels.filter(target.labels.contains)
        guard kept == target.labels else {
            manual.append("\(quote(target.name)) has values the source lacks, or has them in another order; "
                + "PostgreSQL can't remove or reorder them.")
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
            sql = (replacing ? "DROP VIEW \(name);\n\n" : "") + (view.createSQL ?? "") + ";"
        case _ where view.kind == .materializedView:
            sql = (replacing ? "DROP MATERIALIZED VIEW \(name);\n\n" : "")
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

    private mutating func changeIndexes(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        for (left, right) in SchemaComparison.pairedIndexes(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil): keys.append(createIndex(left, on: target.name))
            case (nil, let right?): removals.append(dropIndex(right, on: target.name))
            case (let left?, let right?):
                let isSame = SQLCanonicalText.isSame(left.definition, right.definition, engine: engine)
                if isSame, left.name == right.name { continue }
                if isSame, engine == .postgres {
                    let old = quote(SchemaDescription.ObjectName(schema: target.name.schema, name: right.name))
                    keys.append("ALTER INDEX \(old) RENAME TO \(quote(left.name));")
                } else {
                    drops.append(dropIndex(right, on: target.name))
                    keys.append(createIndex(left, on: target.name))
                }
            case (nil, nil): break
            }
        }
    }

    private static func isSameText(_ left: SchemaDescription.Constraint, _ right: SchemaDescription.Constraint) -> Bool {
        left.definition == right.definition
    }

    private mutating func alterPostgres(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        let table = "ALTER TABLE \(quote(target.name))"
        for (left, right) in SchemaComparison.pairedColumns(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil):
                columns.append(Self.warning(forNew: left) + "\(table) ADD COLUMN \(postgresDefinition(left));")
            case (nil, let right?): removals.append("\(table) DROP COLUMN \(quote(right.name));")
            case (let left?, let right?): changePostgresColumn(left, right, of: source, target)
            case (nil, nil): break
            }
        }
        for (left, right) in SchemaComparison.pairedConstraints(source, target, engine: engine) {
            switch (left, right) {
            case (let left?, nil): append(left, to: target.name)
            case (nil, let right?): removals.append(dropConstraint(right, from: target.name))
            case (let left?, let right?):
                if Self.isSameText(left, right) {
                    if left.name != right.name {
                        keys.append("\(table) RENAME CONSTRAINT \(quote(right.name ?? "")) TO \(quote(left.name ?? ""));")
                    }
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
        guard !facets.isEmpty else { return }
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
            columns.append("-- Fails, changing nothing, if a value doesn't fit or a view reads the column.\n"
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
            case (nil, let right?): removals.append("ALTER TABLE \(name) DROP COLUMN \(quote(right.name));")
            case (let left?, let right?):
                let facets = SchemaComparison.facets(left, right, in: (source, target), engine: engine)
                // Converting the table took the columns with a collation of their own along.
                guard !facets.isEmpty || convertsText && left.collation != nil else { continue }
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
            let isSame = left.flatMap { left in right.map { Self.isSameText(left, $0) && left.name == $0.name } } ?? false
            if isSame { continue }
            if let right {
                if left == nil {
                    removals.append(dropConstraint(right, from: target.name))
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
            if let right {
                guard left != nil else {
                    removals.append(dropIndex(right, on: target.name))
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

    /// SQLite adds and drops columns and nothing else.
    private mutating func alterSQLite(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table) {
        let name = quote(target.name)
        let text = source.createSQL.flatMap { CreateTableText($0, syntax: .sqlite) }
        var added: [String] = []
        var left: [String] = []
        for (new, old) in SchemaComparison.pairedColumns(source, target, engine: engine) {
            switch (new, old) {
            case (let new?, nil):
                let item = text?.item(forColumn: new.name)
                let isKey = source.constraints.contains {
                    ($0.kind == .unique || $0.kind == .primaryKey) && $0.definition.contains(quote(new.name))
                }
                let isStored = if case .generated(_, true) = new.supply { true } else { false }
                if let item, !isKey, !isStored, Self.canAddToSQLiteRows(new, item: item.text) {
                    added.append(item.text)
                    columns.append("ALTER TABLE \(name) ADD COLUMN \(item.text);")
                } else {
                    left.append("new column \(new.name): \(new.summary)")
                }
            case (nil, let old?): removals.append("ALTER TABLE \(name) DROP COLUMN \(quote(old.name));")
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
        if !left.isEmpty {
            manual.append("SQLite can't change these in place, so \(name) has to be rebuilt:\n"
                + left.map { "    " + $0.split(whereSeparator: \.isNewline).joined(separator: " ") }.joined(separator: "\n"))
        }
        changeIndexes(source, target)
    }
}
