import Foundation

/// Reads a `SchemaDescription` through a driver. Reads only, and on a session of its own:
/// the settings it changes to get unambiguous definitions must not reach anybody else's.
public enum SchemaReader {
    public static func describe(_ driver: any DatabaseDriver, engine: DatabaseKind) async throws -> SchemaDescription {
        switch engine {
        case .postgres: try await PostgresSchemaReader(driver).describe()
        case .mysql, .mariadb: try await MySQLSchemaReader(driver).describe(engine: engine)
        case .sqlite: try await SQLiteSchemaReader(driver).describe()
        case .redis: throw DatabaseError.unsupported("Redis has no schema")
        }
    }

    /// The statements MySQL prints for `tables`, by table name. One round trip each, so
    /// only asked for once it is known which tables a script touches.
    public static func createStatements(for tables: [String], _ driver: any DatabaseDriver,
                                        engine: DatabaseKind) async throws -> [String: String] {
        guard engine.isMySQLFamily else { return [:] }
        _ = try await driver.execute("SET SESSION sql_mode = ''", maxRows: nil)
        var statements: [String: String] = [:]
        for table in tables {
            guard let sql = SchemaDDL.showCreateTable(table, schema: nil, for: engine) else { continue }
            let row = try await driver.execute(sql, maxRows: nil).rows.first
            statements[table] = row.flatMap { $0.count > 1 ? $0[1].text : nil }
        }
        return statements
    }
}

private extension [Cell] {
    /// The text of a column, empty for NULL or one the row doesn't have.
    func text(_ index: Int) -> String { index < count ? self[index].text ?? "" : "" }
    func optional(_ index: Int) -> String? { index < count ? self[index].text : nil }
    func flag(_ index: Int) -> Bool { ["true", "t", "1"].contains(text(index)) }
}

// MARK: - PostgreSQL

private struct PostgresSchemaReader {
    let driver: any DatabaseDriver
    init(_ driver: any DatabaseDriver) { self.driver = driver }

    private func rows(_ sql: String) async throws -> [[Cell]] {
        try await driver.execute(sql, maxRows: nil).rows
    }

    /// Leaves out what an extension brought along, and partitions: those come and go with
    /// the data (one per month), their structure being the parent's.
    private static func visible(_ alias: String, version: Int) -> String {
        """
        n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^(pg_(toast|temp)|_timescaledb)'
        AND has_schema_privilege(n.oid, 'USAGE')
        \(version >= 100_000 && alias == "c" ? "AND NOT c.relispartition" : "")
        AND NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.objid = \(alias).oid AND e.deptype = 'e'
                        AND e.classid = '\(alias == "c" ? "pg_class" : "pg_type")'::regclass)
        """
    }

    func describe() async throws -> SchemaDescription {
        // Names then come out qualified whatever the connection's own path is.
        _ = try await rows("SET search_path = ''")
        let version = Int(try await rows("SHOW server_version_num").first?.text(0) ?? "") ?? 0
        let versionText = try await rows("SHOW server_version").first?.text(0) ?? ""
        let visible = Self.visible("c", version: version)
        let tables = "c.relkind IN ('r', 'p', 'v', 'm', 'f') AND \(visible)"

        let relations = try await rows("""
            SELECT c.oid::bigint::text, n.nspname::text, c.relname::text, c.relkind::text,
                   CASE WHEN c.relkind IN ('v', 'm') THEN pg_get_viewdef(c.oid) END,
                   \(version >= 100_000 ? "CASE WHEN c.relkind = 'p' THEN pg_get_partkeydef(c.oid) END" : "NULL::text"),
                   CASE WHEN c.relkind IN ('v', 'm') THEN array_to_string(c.reloptions, ', ') END
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(tables) ORDER BY c.oid
            """)
        let columns = try await rows("""
            SELECT a.attrelid::bigint::text, a.attname::text, format_type(a.atttypid, a.atttypmod), a.attnotnull::text,
                   pg_get_expr(d.adbin, d.adrelid),
                   \(version >= 100_000 ? "a.attidentity::text" : "''"),
                   \(version >= 120_000 ? "a.attgenerated::text" : "''"),
                   CASE WHEN a.attcollation <> t.typcollation THEN
                     (SELECT quote_ident(o.collname) FROM pg_collation o WHERE o.oid = a.attcollation) END,
                   EXISTS (SELECT 1 FROM pg_depend s JOIN pg_class q ON q.oid = s.objid AND q.relkind = 'S'
                           WHERE s.classid = 'pg_class'::regclass AND s.refclassid = 'pg_class'::regclass
                             AND s.refobjid = a.attrelid AND s.refobjsubid = a.attnum AND s.deptype = 'a')::text
            FROM pg_attribute a
            JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_type t ON t.oid = a.atttypid
            LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attnum > 0 AND NOT a.attisdropped AND \(tables)
            ORDER BY a.attrelid, a.attnum
            """)
        let constraints = try await rows("""
            SELECT k.conrelid::bigint::text, k.conname::text, k.contype::text, pg_get_constraintdef(k.oid)
            FROM pg_constraint k
            JOIN pg_class c ON c.oid = k.conrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE k.contype IN ('p', 'f', 'u', 'c', 'x') AND \(tables)
                  \(version >= 110_000 ? "AND k.conparentid = 0" : "")
            ORDER BY k.conrelid, k.conname
            """)
        let indexes = try await rows("""
            SELECT i.indrelid::bigint::text, x.relname::text, i.indisunique::text,
                   split_part(pg_get_indexdef(i.indexrelid),
                              ' ON ' || CASE WHEN pg_get_indexdef(i.indexrelid) LIKE '% ON ONLY %' AND c.relkind = 'p'
                                             THEN 'ONLY ' ELSE '' END
                              || quote_ident(n.nspname) || '.' || quote_ident(c.relname) || ' ', 2)
            FROM pg_index i JOIN pg_class x ON x.oid = i.indexrelid
            JOIN pg_class c ON c.oid = i.indrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(tables) AND NOT EXISTS (SELECT 1 FROM pg_constraint k
                                            WHERE k.conindid = i.indexrelid AND k.contype IN ('p', 'u', 'x'))
            ORDER BY i.indrelid, x.relname
            """)
        let labels = try await rows("""
            SELECT n.nspname::text, t.typname::text, l.enumlabel::text
            FROM pg_enum l JOIN pg_type t ON t.oid = l.enumtypid JOIN pg_namespace n ON n.oid = t.typnamespace
            WHERE \(Self.visible("t", version: version))
            ORDER BY n.nspname, t.typname, l.enumsortorder
            """)
        let sequences = version < 100_000 ? [] : try await rows("""
            SELECT n.nspname::text, c.relname::text, format_type(s.seqtypid, NULL), s.seqincrement::text, s.seqmin::text,
                   s.seqmax::text, s.seqstart::text, s.seqcache::text, s.seqcycle::text
            FROM pg_sequence s JOIN pg_class c ON c.oid = s.seqrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(visible) AND NOT EXISTS (
                SELECT 1 FROM pg_depend o WHERE o.classid = 'pg_class'::regclass AND o.objid = c.oid
                                                AND o.deptype IN ('a', 'i'))
            ORDER BY n.nspname, c.relname
            """)
        let schemas = try await rows("""
            SELECT n.nspname::text FROM pg_namespace n
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^(pg_|_timescaledb)'
            ORDER BY n.nspname
            """)

        let columnsByTable = Dictionary(grouping: columns) { $0.text(0) }
        let constraintsByTable = Dictionary(grouping: constraints) { $0.text(0) }
        let indexesByTable = Dictionary(grouping: indexes) { $0.text(0) }
        var description = SchemaDescription(engine: .postgres, serverVersion: versionText, schemas: schemas.map { $0.text(0) })
        for row in relations {
            let id = row.text(0)
            let kind: SchemaDescription.Table.Kind = switch row.text(3) {
            case "v": .view
            case "m": .materializedView
            case "f": .foreignTable
            default: .table
            }
            var options: [SchemaDescription.Option] = []
            if let key = row.optional(5) { options.append(.init(.partitioning, key)) }
            if let settings = row.optional(6), !settings.isEmpty { options.append(.init(.settings, settings)) }
            description.tables.append(.init(
                name: .init(schema: row.text(1), name: row.text(2)), kind: kind,
                columns: (columnsByTable[id] ?? []).map(Self.column),
                indexes: (indexesByTable[id] ?? []).map {
                    .init(name: $0.text(1), qualifier: $0.flag(2) ? "UNIQUE" : "", body: $0.text(3))
                },
                constraints: (constraintsByTable[id] ?? []).map(Self.constraint),
                options: options, query: row.optional(4).map(Self.trimmedQuery)))
        }
        for row in labels {
            let name = SchemaDescription.ObjectName(schema: row.text(0), name: row.text(1))
            if description.enums.last?.name == name {
                description.enums[description.enums.count - 1].labels.append(row.text(2))
            } else {
                description.enums.append(.init(name: name, labels: [row.text(2)]))
            }
        }
        description.sequences = sequences.map {
            .init(name: .init(schema: $0.text(0), name: $0.text(1)),
                  definition: "AS \($0.text(2)) INCREMENT BY \($0.text(3)) MINVALUE \($0.text(4)) MAXVALUE \($0.text(5)) "
                    + "START WITH \($0.text(6)) CACHE \($0.text(7))\($0.flag(8) ? " CYCLE" : " NO CYCLE")")
        }
        return description
    }

    private static func column(_ row: [Cell]) -> SchemaDescription.Column {
        let expression = row.optional(4)
        var supply: SchemaDescription.Column.Supply?
        var defaultValue = expression
        if row.text(6) == "s" || row.text(6) == "v" {
            supply = .generated(expression: expression ?? "", isStored: row.text(6) == "s")
            defaultValue = nil
        } else if !row.text(5).isEmpty {
            supply = .identity(always: row.text(5) == "a")
        } else if row.flag(8), expression?.hasPrefix("nextval(") == true {
            // The default only names the column's own sequence.
            supply = .serial
            defaultValue = nil
        }
        return .init(name: row.text(1), type: row.text(2), isNullable: !row.flag(3), defaultValue: defaultValue,
                     supply: supply, collation: row.optional(7))
    }

    private static func constraint(_ row: [Cell]) -> SchemaDescription.Constraint {
        let kind: SchemaDescription.Constraint.Kind = switch row.text(2) {
        case "p": .primaryKey
        case "f": .foreignKey
        case "u": .unique
        case "x": .exclusion
        default: .check
        }
        return .init(kind: kind, name: row.text(1), definition: row.text(3))
    }

    private static func trimmedQuery(_ text: String) -> String {
        var query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.hasSuffix(";") { query.removeLast() }
        return query
    }
}

// MARK: - MySQL and MariaDB

struct MySQLSchemaReader {
    let driver: any DatabaseDriver
    init(_ driver: any DatabaseDriver) { self.driver = driver }

    private func rows(_ sql: String) async throws -> [[Cell]] {
        try await driver.execute(sql, maxRows: nil).rows
    }

    /// What older servers don't have: they refuse the query, which then means "none".
    private func optionalRows(_ sql: String) async throws -> [[Cell]] {
        do { return try await rows(sql) } catch DatabaseError.queryFailed { return [] }
    }

    func describe(engine: DatabaseKind) async throws -> SchemaDescription {
        _ = try await rows("SET SESSION sql_mode = ''")
        let server = try await rows("SELECT VERSION(), DATABASE()").first ?? []
        let version = server.text(0), database = server.text(1)
        let isMariaDB = version.localizedCaseInsensitiveContains("mariadb")

        let tables = try await rows("""
            SELECT TABLE_NAME, TABLE_TYPE, ENGINE, TABLE_COLLATION FROM information_schema.TABLES
            WHERE TABLE_SCHEMA = DATABASE() AND TABLE_TYPE IN ('BASE TABLE', 'VIEW', 'SYSTEM VERSIONED')
            ORDER BY TABLE_NAME
            """)
        let columns = try await rows("""
            SELECT TABLE_NAME, COLUMN_NAME, COLUMN_TYPE, IS_NULLABLE, COLUMN_DEFAULT, EXTRA, COLLATION_NAME,
                   GENERATION_EXPRESSION
            FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE()
            ORDER BY TABLE_NAME, ORDINAL_POSITION
            """)
        let views = try await rows("""
            SELECT TABLE_NAME, VIEW_DEFINITION, SECURITY_TYPE, CHECK_OPTION FROM information_schema.VIEWS
            WHERE TABLE_SCHEMA = DATABASE()
            """)
        let keyColumns = try await rows("""
            SELECT TABLE_NAME, CONSTRAINT_NAME, COLUMN_NAME, REFERENCED_TABLE_SCHEMA, REFERENCED_TABLE_NAME,
                   REFERENCED_COLUMN_NAME
            FROM information_schema.KEY_COLUMN_USAGE
            WHERE TABLE_SCHEMA = DATABASE() AND REFERENCED_TABLE_NAME IS NOT NULL
            ORDER BY TABLE_NAME, CONSTRAINT_NAME, ORDINAL_POSITION
            """)
        let rules = try await rows("""
            SELECT TABLE_NAME, CONSTRAINT_NAME, UPDATE_RULE, DELETE_RULE
            FROM information_schema.REFERENTIAL_CONSTRAINTS WHERE CONSTRAINT_SCHEMA = DATABASE()
            """)
        func statistics(expression: String) -> String {
            """
            SELECT TABLE_NAME, INDEX_NAME, NON_UNIQUE, COLUMN_NAME, SUB_PART, COLLATION, INDEX_TYPE, \(expression)
            FROM information_schema.STATISTICS WHERE TABLE_SCHEMA = DATABASE()
            ORDER BY TABLE_NAME, INDEX_NAME, SEQ_IN_INDEX
            """
        }
        // Indexes on expressions came with MySQL 8.
        var indexRows = try await optionalRows(statistics(expression: "EXPRESSION"))
        if indexRows.isEmpty { indexRows = try await rows(statistics(expression: "NULL")) }
        var checks: [[Cell]]
        if isMariaDB {
            checks = try await optionalRows("""
                SELECT TABLE_NAME, CONSTRAINT_NAME, CHECK_CLAUSE, LEVEL FROM information_schema.CHECK_CONSTRAINTS
                WHERE CONSTRAINT_SCHEMA = DATABASE() ORDER BY TABLE_NAME, CONSTRAINT_NAME
                """)
            if checks.isEmpty {
                // Before `LEVEL`, a column's own check is known by bearing its name.
                checks = try await optionalRows("""
                    SELECT c.TABLE_NAME, c.CONSTRAINT_NAME, c.CHECK_CLAUSE,
                           IF(EXISTS (SELECT 1 FROM information_schema.COLUMNS k WHERE k.TABLE_SCHEMA = DATABASE()
                                      AND k.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.CONSTRAINT_NAME), 'Column', 'Table')
                    FROM information_schema.CHECK_CONSTRAINTS c
                    WHERE c.CONSTRAINT_SCHEMA = DATABASE() ORDER BY c.TABLE_NAME, c.CONSTRAINT_NAME
                    """)
            }
        } else {
            checks = try await optionalRows("""
                SELECT t.TABLE_NAME, c.CONSTRAINT_NAME, c.CHECK_CLAUSE, 'Table'
                FROM information_schema.CHECK_CONSTRAINTS c
                JOIN information_schema.TABLE_CONSTRAINTS t
                  ON t.CONSTRAINT_SCHEMA = c.CONSTRAINT_SCHEMA AND t.CONSTRAINT_NAME = c.CONSTRAINT_NAME
                WHERE c.CONSTRAINT_SCHEMA = DATABASE() ORDER BY t.TABLE_NAME, c.CONSTRAINT_NAME
                """)
        }

        func byTable(_ rows: [[Cell]]) -> [String: [[Cell]]] { Dictionary(grouping: rows) { $0.text(0) } }
        let columnsByTable = byTable(columns), indexesByTable = byTable(indexRows), checksByTable = byTable(checks)
        let keysByTable = byTable(keyColumns), rulesByTable = byTable(rules)
        let viewsByName = byTable(views)
        let quote = DatabaseKind.mysql.dialect.quote

        var description = SchemaDescription(engine: engine, serverVersion: version)
        for row in tables {
            let name = row.text(0)
            if row.text(1) == "VIEW" {
                // Qualified with the database it lives in, which is what differs by design.
                let view = viewsByName[name]?.first ?? []
                let query = view.text(1).replacingOccurrences(of: quote(database) + ".", with: "")
                var options: [SchemaDescription.Option] = []
                if view.text(2).uppercased() == "INVOKER" { options.append(.init(.viewSecurity, "SQL SECURITY INVOKER")) }
                let check = view.text(3).uppercased()
                if check == "LOCAL" || check == "CASCADED" { options.append(.init(.checkOption, "WITH \(check) CHECK OPTION")) }
                description.tables.append(.init(name: .init(name: name), kind: .view, options: options, query: query))
                continue
            }
            var columnChecks: [String: String] = [:]
            var constraints: [SchemaDescription.Constraint] = []
            for check in checksByTable[name] ?? [] {
                if check.text(3) == "Column" {
                    columnChecks[check.text(1).lowercased()] = check.text(2)
                } else {
                    let clause = isMariaDB ? check.text(2) : Self.catalogExpression(check.text(2))
                    constraints.append(.init(kind: .check, name: check.text(1),
                                             definition: "CHECK \(clause.hasPrefix("(") ? clause : "(\(clause))")"))
                }
            }
            let actions = Dictionary((rulesByTable[name] ?? []).map { ($0.text(1), ($0.text(2), $0.text(3))) },
                                     uniquingKeysWith: { first, _ in first })
            constraints += Self.grouped(keysByTable[name] ?? [], by: 1).map { key, parts in
                Self.foreignKey(name: key, parts: parts, rules: actions[key] ?? ("", ""), database: database)
            }
            var indexes: [SchemaDescription.Index] = []
            for (index, parts) in Self.grouped(indexesByTable[name] ?? [], by: 1) {
                let body = Self.indexBody(parts)
                if index == "PRIMARY" {
                    constraints.insert(.init(kind: .primaryKey, definition: "PRIMARY KEY \(body)"), at: 0)
                } else {
                    let type = parts[0].text(6).uppercased()
                    let qualifier = ["FULLTEXT", "SPATIAL"].contains(type) ? type : parts[0].text(2) == "0" ? "UNIQUE" : ""
                    indexes.append(.init(name: index, qualifier: qualifier,
                                         body: body + (type == "HASH" ? " USING HASH" : "")))
                }
            }
            var options: [SchemaDescription.Option] = []
            if let storage = row.optional(2) { options.append(.init(.storageEngine, storage)) }
            let collation = row.optional(3).map(Self.canonicalCollation)
            if let collation { options.append(.init(.collation, collation)) }
            description.tables.append(.init(
                name: .init(name: name),
                columns: (columnsByTable[name] ?? []).map {
                    Self.column($0, isMariaDB: isMariaDB, tableCollation: collation,
                                check: columnChecks[$0.text(1).lowercased()])
                },
                indexes: indexes, constraints: constraints, options: options))
        }
        return description
    }

    /// An expression as MySQL's catalog holds it, made SQL again: string literals come
    /// escaped (`_utf8mb4\'new\'`), and checks are encoded as UTF-8 twice, so that each
    /// byte of `ů` reads as a character of its own. Text that isn't like that is left alone.
    static func catalogExpression(_ text: String) -> String {
        let bytes = text.unicodeScalars.compactMap { UInt8(exactly: $0.value) }
        let decoded = bytes.count == text.unicodeScalars.count ? String(validating: bytes, as: UTF8.self) ?? text : text
        guard let quote = decoded.firstIndex(of: "'"), quote > decoded.startIndex,
              decoded[decoded.index(before: quote)] == "\\" else { return decoded }
        var result = "", isEscaped = false
        for character in decoded {
            if isEscaped {
                if character != "'", character != "\\" { result.append("\\") }
                result.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else {
                result.append(character)
            }
        }
        return isEscaped ? result + "\\" : result
    }

    /// Rows sharing the value of a column, in the order the first of each came.
    private static func grouped(_ rows: [[Cell]], by column: Int) -> [(key: String, rows: [[Cell]])] {
        var groups: [(key: String, rows: [[Cell]])] = []
        for row in rows {
            if groups.last?.key == row.text(column) {
                groups[groups.count - 1].rows.append(row)
            } else {
                groups.append((row.text(column), [row]))
            }
        }
        return groups
    }

    private static func indexBody(_ parts: [[Cell]]) -> String {
        let quote = DatabaseKind.mysql.dialect.quote
        let keys = parts.map { part -> String in
            var key = part.optional(3).map(quote) ?? "(\(catalogExpression(part.text(7))))"
            if let length = part.optional(4) { key += "(\(length))" }
            return key + (part.text(5) == "D" ? " DESC" : "")
        }
        return "(\(keys.joined(separator: ", ")))"
    }

    private static func foreignKey(name: String, parts: [[Cell]], rules: (update: String, delete: String),
                                   database: String) -> SchemaDescription.Constraint {
        let quote = DatabaseKind.mysql.dialect.quote
        let schema = parts[0].text(3)
        let target = (schema.caseInsensitiveCompare(database) == .orderedSame ? "" : quote(schema) + ".") + quote(parts[0].text(4))
        func list(_ column: Int) -> String { parts.map { quote($0.text(column)) }.joined(separator: ", ") }
        var definition = "FOREIGN KEY (\(list(2))) REFERENCES \(target) (\(list(5)))"
        // MySQL calls the default NO ACTION, MariaDB RESTRICT, and they do the same.
        func action(_ event: String, _ rule: String) -> String {
            ["", "NO ACTION", "RESTRICT"].contains(rule) ? "" : " ON \(event) \(rule)"
        }
        definition += action("DELETE", rules.delete) + action("UPDATE", rules.update)
        return .init(kind: .foreignKey, name: name, definition: definition)
    }

    private static func column(_ row: [Cell], isMariaDB: Bool, tableCollation: String?,
                               check: String?) -> SchemaDescription.Column {
        let extra = row.text(5).lowercased()
        let isNullable = row.text(3) == "YES"
        var supply: SchemaDescription.Column.Supply?
        if let expression = row.optional(7), !expression.isEmpty {
            supply = .generated(expression: withoutOuterParentheses(isMariaDB ? expression : catalogExpression(expression)),
                                isStored: !extra.contains("virtual"))
        } else if extra.contains("auto_increment") {
            supply = .autoIncrement
        }
        var type = canonicalType(row.text(2))
        var check = check
        let isExpression = extra.contains("default_generated")
        // MariaDB's JSON is text with a check.
        if type == "longtext", check?.lowercased().hasPrefix("json_valid(") == true {
            type = "json"
            check = nil
        }
        let collation = row.optional(6).map(canonicalCollation)
        let onUpdate = extra.range(of: "on update ").map { canonicalTimestamp(String(extra[$0.upperBound...])) }
        return .init(
            name: row.text(1), type: type, isNullable: isNullable,
            defaultValue: supply == nil ? canonicalDefault(
                isExpression && !isMariaDB ? row.optional(4).map(catalogExpression) : row.optional(4),
                type: type, isExpression: isExpression, isMariaDB: isMariaDB) : nil,
            supply: supply,
            // Going by the table's own is the rule, so only an exception is worth a word.
            collation: type == "json" || collation == tableCollation ? nil : collation,
            onUpdate: onUpdate, check: check)
    }

    /// MySQL 8.0.19 stopped printing the display width of integers, which never limited
    /// anything; `tinyint(1)` stays, being how a boolean is told from a number.
    static func canonicalType(_ type: String) -> String {
        guard !type.contains("zerofill") else { return type }
        for name in ["tinyint", "smallint", "mediumint", "bigint", "int", "year"] where type.hasPrefix(name + "(") {
            guard let close = type.firstIndex(of: ")") else { return type }
            let width = type[type.index(type.startIndex, offsetBy: name.count + 1)..<close]
            return name == "tinyint" && width == "1" ? type : name + type[type.index(after: close)...]
        }
        return type
    }

    /// MySQL wraps a whole expression in parentheses, MariaDB doesn't.
    static func withoutOuterParentheses(_ expression: String) -> String {
        let code = SQLTokens(expression, syntax: .mysql).code()
        guard code.count > 2, code[0].isSymbol("("), code[code.count - 1].isSymbol(")"),
              code.dropFirst().dropLast().allSatisfy({ $0.depth > 0 }) else { return expression }
        return withoutOuterParentheses(String(expression.dropFirst().dropLast()))
    }

    /// `utf8` became `utf8mb3` in name only.
    static func canonicalCollation(_ name: String) -> String {
        name.hasPrefix("utf8_") ? "utf8mb3_" + name.dropFirst(5) : name
    }

    private static func canonicalTimestamp(_ text: String) -> String {
        let upper = text.trimmingCharacters(in: .whitespaces).uppercased()
        guard upper.hasPrefix("CURRENT_TIMESTAMP") else { return text }
        return upper.hasSuffix("()") ? String(upper.dropLast(2)) : upper
    }

    /// The default as SQL. MySQL reports a literal bare (`new`), MariaDB as written
    /// (`'new'`, `0`, and `NULL` for none).
    static func canonicalDefault(_ value: String?, type: String, isExpression: Bool, isMariaDB: Bool) -> String? {
        guard let value else { return nil }
        if value.uppercased().hasPrefix("CURRENT_TIMESTAMP") { return canonicalTimestamp(value) }
        if isMariaDB {
            if value.uppercased() == "NULL" { return nil }
            return SQLTypes.looksNumeric(value) ? "'\(value)'" : value
        }
        if isExpression || type.hasPrefix("bit") { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }
}

// MARK: - SQLite

private struct SQLiteSchemaReader {
    let driver: any DatabaseDriver
    init(_ driver: any DatabaseDriver) { self.driver = driver }

    private func rows(_ sql: String) async throws -> [[Cell]] {
        try await driver.execute(sql, maxRows: nil).rows
    }

    func describe() async throws -> SchemaDescription {
        let version = try await rows("SELECT sqlite_version()").first?.text(0) ?? ""
        let master = try await rows("""
            SELECT type, name, tbl_name, sql FROM sqlite_master
            WHERE type IN ('table', 'view', 'index') AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name
            """)
        // The columns of a virtual table belong to its module, which may not be loaded.
        let ordinary = "m.type = 'table' AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND m.sql NOT LIKE 'CREATE VIRTUAL%'"
        let columns = try await rows("""
            SELECT m.name, p.name, p.type, p."notnull", p.dflt_value, p.pk, p.hidden
            FROM sqlite_master m JOIN pragma_table_xinfo(m.name) p WHERE \(ordinary) ORDER BY m.name, p.cid
            """)
        let keys = try await rows("""
            SELECT m.name, f.id, f."table", f."from", f."to", f.on_update, f.on_delete
            FROM sqlite_master m JOIN pragma_foreign_key_list(m.name) f WHERE \(ordinary) ORDER BY m.name, f.id, f.seq
            """)
        let uniques = try await rows("""
            SELECT m.name, l.name, i.name
            FROM sqlite_master m JOIN pragma_index_list(m.name) l JOIN pragma_index_info(l.name) i
            WHERE \(ordinary) AND l.origin = 'u' ORDER BY m.name, l.seq, i.seqno
            """)
        func byTable(_ rows: [[Cell]]) -> [String: [[Cell]]] { Dictionary(grouping: rows) { $0.text(0) } }
        let columnsByTable = byTable(columns), keysByTable = byTable(keys), uniquesByTable = byTable(uniques)
        let indexesByTable = Dictionary(grouping: master.filter { $0.text(0) == "index" }) { $0.text(2).lowercased() }

        var description = SchemaDescription(engine: .sqlite, serverVersion: version)
        for row in master where row.text(0) != "index" {
            let name = row.text(1), sql = row.text(3)
            if row.text(0) == "view" {
                description.tables.append(.init(name: .init(name: name), kind: .view, query: Self.query(ofView: sql),
                                                createSQL: sql))
                continue
            }
            let text = CreateTableText(sql, syntax: .sqlite)
            let columnRows = columnsByTable[name] ?? []
            var constraints: [SchemaDescription.Constraint] = []
            let primary = columnRows.filter { $0.text(5) != "0" }.sorted { (Int($0.text(5)) ?? 0) < (Int($1.text(5)) ?? 0) }
            if !primary.isEmpty {
                constraints.append(.init(kind: .primaryKey, definition: "PRIMARY KEY \(Self.list(primary.map { $0.text(1) }))"))
            }
            for (_, parts) in Self.grouped(uniquesByTable[name] ?? [], by: 1) {
                constraints.append(.init(kind: .unique, definition: "UNIQUE \(Self.list(parts.map { $0.text(2) }))"))
            }
            for (_, parts) in Self.grouped(keysByTable[name] ?? [], by: 1) {
                constraints.append(Self.foreignKey(parts))
            }
            constraints += (text?.checks ?? []).map { .init(kind: .check, definition: "CHECK (\($0))") }
            let isAutoIncrement = SQLTokens(sql, syntax: .sqlite).code().contains { $0.isWord("AUTOINCREMENT") }
            var options: [SchemaDescription.Option] = []
            if let text, !text.options.isEmpty {
                options.append(.init(.settings, text.options.components(separatedBy: ", ").sorted().joined(separator: ", ")))
            }
            description.tables.append(.init(
                name: .init(name: name),
                columns: columnRows.filter { $0.text(6) != "1" }.map {
                    Self.column($0, text: text, isAutoIncrement: isAutoIncrement)
                },
                indexes: (indexesByTable[name.lowercased()] ?? []).compactMap(Self.index),
                constraints: constraints, options: options,
                // Nothing else says how a virtual table differs from another.
                query: columnRows.isEmpty ? sql : nil, createSQL: sql))
        }
        return description
    }

    private static func grouped(_ rows: [[Cell]], by column: Int) -> [(key: String, rows: [[Cell]])] {
        var groups: [(key: String, rows: [[Cell]])] = []
        for row in rows {
            if groups.last?.key == row.text(column) {
                groups[groups.count - 1].rows.append(row)
            } else {
                groups.append((row.text(column), [row]))
            }
        }
        return groups
    }

    private static func list(_ names: [String]) -> String {
        "(\(names.map(DatabaseKind.sqlite.dialect.quote).joined(separator: ", ")))"
    }

    private static func foreignKey(_ parts: [[Cell]]) -> SchemaDescription.Constraint {
        var definition = "FOREIGN KEY \(list(parts.map { $0.text(3) })) REFERENCES "
            + DatabaseKind.sqlite.dialect.quote(parts[0].text(2))
        // Left out, the reference is to the primary key.
        let targets = parts.compactMap { $0.optional(4) }
        if targets.count == parts.count { definition += " \(list(targets))" }
        if parts[0].text(6) != "NO ACTION" { definition += " ON DELETE \(parts[0].text(6))" }
        if parts[0].text(5) != "NO ACTION" { definition += " ON UPDATE \(parts[0].text(5))" }
        return .init(kind: .foreignKey, definition: definition)
    }

    private static func column(_ row: [Cell], text: CreateTableText?, isAutoIncrement: Bool) -> SchemaDescription.Column {
        let name = row.text(1), hidden = row.text(6)
        var supply: SchemaDescription.Column.Supply?
        if hidden == "2" || hidden == "3" {
            supply = .generated(expression: text?.generatedExpression(ofColumn: name) ?? "", isStored: hidden == "3")
        } else if isAutoIncrement, row.text(5) != "0" {
            supply = .autoIncrement
        }
        return .init(name: name, type: row.text(2), isNullable: !row.flag(3), defaultValue: row.optional(4),
                     supply: supply, collation: text?.collation(ofColumn: name))
    }

    /// `CREATE [UNIQUE] INDEX name ON table (…) [WHERE …]`
    private static func index(_ row: [Cell]) -> SchemaDescription.Index? {
        let source = SQLTokens(row.text(3), syntax: .sqlite)
        let code = source.code()
        guard let open = code.first(where: { $0.isSymbol("(") }), let last = code.last else { return nil }
        return .init(name: row.text(1), qualifier: code.count > 1 && code[1].isWord("UNIQUE") ? "UNIQUE" : "",
                     body: source.text(open.range.lowerBound..<last.range.upperBound))
    }

    private static func query(ofView sql: String) -> String {
        let source = SQLTokens(sql, syntax: .sqlite)
        let code = source.code()
        guard let keyword = code.firstIndex(where: { $0.isWord("AS") && $0.depth == 0 }), keyword + 1 < code.count,
              let last = code.last else { return sql }
        // The column list, when the view has one, decides its names.
        let names = code[..<keyword].first { $0.isSymbol("(") }.map {
            source.text($0.range.lowerBound..<code[keyword - 1].range.upperBound) + " AS "
        } ?? ""
        return names + source.text(code[keyword + 1].range.lowerBound..<last.range.upperBound)
    }
}
