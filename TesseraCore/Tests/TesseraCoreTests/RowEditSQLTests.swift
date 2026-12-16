import XCTest
@testable import DBKit

/// Unit tests for the pure edit/data-view SQL generation — the code that writes to
/// the user's database, exercised without any live connection.
final class RowEditSQLTests: XCTestCase {

    private let pg: any SQLDialect = DatabaseKind.postgres.dialect

    private func result(_ columns: [(String, String)], _ rows: [[String?]]) -> QueryResult {
        QueryResult(columns: columns.map { ColumnDescriptor(name: $0.0, typeName: $0.1) },
                    rows: rows.map { $0.map { Cell($0) } })
    }

    private func usersResult() -> QueryResult {
        result([("id", "INTEGER"), ("name", "text"), ("active", "boolean")],
               [["1", "Alice", "true"], ["2", "Bob", "false"]])
    }

    private let users = EditSource(schema: "public", table: "users",
                                   primaryKeys: ["id"], autoIncrementColumns: ["id"])

    // MARK: Statement generation

    func testUpdateQuotingAcrossDialects() {
        // The same edit must come out with each engine's own identifier quoting —
        // these statements run against the user's database on commit.
        let edits: [Int: [String: String?]] = [0: ["name": "O'Brien"]]
        let cases: [(DatabaseKind, String)] = [
            (.postgres, #"UPDATE "public"."users" SET "name" = 'O''Brien' WHERE "id" IN (1);"#),
            (.mysql, "UPDATE `public`.`users` SET `name` = 'O''Brien' WHERE `id` IN (1);"),
            (.sqlite, #"UPDATE "public"."users" SET "name" = 'O''Brien' WHERE "id" IN (1);"#),
        ]
        for (kind, expected) in cases {
            let stmts = RowEditSQL.statements(source: users, result: usersResult(),
                                              edits: edits, deletes: [], inserts: [],
                                              dialect: kind.dialect)
            XCTAssertEqual(stmts, [expected], "\(kind) dialect")
        }
    }

    func testUpdateUsesInClauseAndEscapes() {
        let stmts = RowEditSQL.statements(source: users, result: usersResult(),
                                          edits: [0: ["name": "O'Brien"]], deletes: [], inserts: [],
                                          dialect: pg)
        XCTAssertEqual(stmts, [#"UPDATE "public"."users" SET "name" = 'O''Brien' WHERE "id" IN (1);"#])
    }

    func testNumericColumnValueIsUnquoted() {
        let stmts = RowEditSQL.statements(source: users, result: usersResult(),
                                          edits: [1: ["id": "99"]], deletes: [], inserts: [], dialect: pg)
        // id is numeric → RHS unquoted; the IN key is the (numeric) old id, also unquoted.
        XCTAssertEqual(stmts, [#"UPDATE "public"."users" SET "id" = 99 WHERE "id" IN (2);"#])
    }

    func testSetToNullEmitsNULL() {
        let stmts = RowEditSQL.statements(source: users, result: usersResult(),
                                          edits: [0: ["name": nil]], deletes: [], inserts: [], dialect: pg)
        XCTAssertEqual(stmts, [#"UPDATE "public"."users" SET "name" = NULL WHERE "id" IN (1);"#])
    }

    func testDeleteInsertAndUpdateOrderAndCollapse() {
        let stmts = RowEditSQL.statements(
            source: users, result: usersResult(),
            edits: [0: ["active": "false"]], deletes: [1], inserts: [["name": Cell("Carol")]], dialect: pg)
        XCTAssertEqual(stmts, [
            #"DELETE FROM "public"."users" WHERE "id" IN (2);"#,
            #"UPDATE "public"."users" SET "active" = 'false' WHERE "id" IN (1);"#,
            // id is auto-increment → omitted; active never set → omitted.
            #"INSERT INTO "public"."users" ("name") VALUES ('Carol');"#,
        ])
    }

    func testIdenticalEditsCollapseIntoOneUpdate() {
        let stmts = RowEditSQL.statements(
            source: users, result: usersResult(),
            edits: [0: ["active": "false"], 1: ["active": "false"]], deletes: [], inserts: [], dialect: pg)
        XCTAssertEqual(stmts, [#"UPDATE "public"."users" SET "active" = 'false' WHERE "id" IN (1, 2);"#])
    }

    func testKeylessTableMatchesAllColumns() {
        let source = EditSource(schema: "public", table: "logs", primaryKeys: [], autoIncrementColumns: [])
        let res = result([("a", "INTEGER"), ("b", "text")], [["1", "x"]])
        let stmts = RowEditSQL.statements(source: source, result: res,
                                          edits: [0: ["b": "y"]], deletes: [], inserts: [], dialect: pg)
        XCTAssertEqual(stmts, [#"UPDATE "public"."logs" SET "b" = 'y' WHERE "a" = 1 AND "b" = 'x';"#])
    }

    // MARK: Cell edit tracking

    func testEditRecordsNewValue() {
        let edits = RowEditSQL.applyingEdit(to: nil, column: "name", newValue: "Bob", original: "Alice")
        XCTAssertEqual(edits?["name"], "Bob")
    }

    func testEditBackToOriginalDropsTheEdit() {
        // A row already edited, then set back to the fetched original → no edits left.
        let edits = RowEditSQL.applyingEdit(to: ["name": "Bob"], column: "name",
                                            newValue: "Alice", original: "Alice")
        XCTAssertNil(edits)
    }

    func testSetToNullIsRecordedDistinctFromDrop() {
        // Setting a non-null cell to NULL is a real edit (key present, value nil).
        let edits = RowEditSQL.applyingEdit(to: nil, column: "name", newValue: nil, original: "Alice")
        XCTAssertNotNil(edits)
        XCTAssertTrue(edits!.keys.contains("name"))
        XCTAssertEqual(edits!["name"], .some(nil))
    }

    func testSettingAlreadyNullCellIsANoOp() {
        let edits = RowEditSQL.applyingEdit(to: nil, column: "name", newValue: nil, original: nil)
        XCTAssertNil(edits)
    }

    // MARK: Editable-source detection

    private func schema() -> DatabaseTree {
        DatabaseTree(databaseName: "shop", schemas: [SchemaNamespace(name: "public", tables: [
            SchemaTable(name: "users", columns: [
                SchemaColumn(name: "id", dataType: "int8", isPrimaryKey: true, isAutoIncrement: true),
                SchemaColumn(name: "name", dataType: "text"),
            ]),
            SchemaTable(name: "events", columns: [SchemaColumn(name: "payload", dataType: "text")]),
        ])])
    }

    private let cols = [ColumnDescriptor(name: "id", typeName: "int8"),
                        ColumnDescriptor(name: "name", typeName: "text")]

    func testDetectEditableSelectStar() {
        let src = RowEditSQL.detectEditSource(sql: "SELECT * FROM users", columns: cols, schema: schema(), dialect: pg)
        XCTAssertEqual(src, EditSource(schema: "public", table: "users",
                                       primaryKeys: ["id"], autoIncrementColumns: ["id"]))
    }

    func testDetectRejectsJoinAndProjection() {
        XCTAssertNil(RowEditSQL.detectEditSource(sql: "SELECT * FROM users JOIN a ON a.id = users.id",
                                                 columns: cols, schema: schema(), dialect: pg))
        XCTAssertNil(RowEditSQL.detectEditSource(sql: "SELECT id, name FROM users",
                                                 columns: cols, schema: schema(), dialect: pg))
    }

    func testDetectRejectsWhenPrimaryKeyMissingFromResult() {
        let noID = [ColumnDescriptor(name: "name", typeName: "text")]
        XCTAssertNil(RowEditSQL.detectEditSource(sql: "SELECT * FROM users", columns: noID, schema: schema(), dialect: pg))
    }

    func testDetectKeylessTableFallsBack() {
        let src = RowEditSQL.detectEditSource(sql: "SELECT * FROM events",
                                              columns: [ColumnDescriptor(name: "payload", typeName: "text")],
                                              schema: schema(), dialect: pg)
        XCTAssertEqual(src?.primaryKeys, [])
        XCTAssertEqual(src?.table, "events")
    }

    private func detect(_ sql: String, _ dialect: (any SQLDialect)? = nil,
                        origin: ColumnOrigin? = nil) -> EditSource? {
        RowEditSQL.detectEditSource(
            sql: sql, columns: cols.map { ColumnDescriptor(name: $0.name, typeName: $0.typeName, origin: origin) },
            schema: schema(), dialect: dialect ?? pg)
    }

    /// Each returns rows that aren't simply rows of `users`; writing them back would
    /// change the wrong table.
    func testDetectRejectsCombinedSources() {
        for sql in ["SELECT * FROM users, events", "SELECT * FROM users EXCEPT SELECT * FROM events",
                    "SELECT * FROM users INTERSECT SELECT * FROM events", "SELECT * FROM users NATURAL JOIN events",
                    "SELECT * FROM users; SELECT * FROM events", "SELECT DISTINCT * FROM users",
                    "SELECT * FROM (SELECT * FROM users) u", "SELECT * FROM users()"] {
            XCTAssertNil(detect(sql), sql)
        }
    }

    func testDetectAcceptsWhatFollowsTheTable() {
        for sql in ["SELECT * FROM users u WHERE id IN (SELECT 1, 2) ORDER BY id LIMIT 5;",
                    "SELECT u.* FROM public.users AS u -- mine", #"select * from "users""#] {
            XCTAssertEqual(detect(sql)?.table, "users", sql)
        }
        XCTAssertNil(detect(#"SELECT * FROM "Users""#), "a quoted name is case-sensitive")
    }

    /// The server's own word on which table was read beats the name in the text.
    func testDetectTrustsTheServersOrigin() {
        XCTAssertNil(detect("SELECT * FROM users", origin: .id(42)))
        XCTAssertNil(detect("SELECT * FROM users", MySQLDialect(), origin: .name(schema: "public", table: "people")))
        XCTAssertEqual(detect("SELECT * FROM users", MySQLDialect(),
                              origin: .name(schema: "public", table: "users"))?.table, "users")
    }

    // MARK: How many rows a write is meant to touch

    func testStepsCarryTheExpectedRowCount() {
        let steps = RowEditSQL.steps(source: users, result: usersResult(),
                                     edits: [0: ["active": "false"], 1: ["active": "false"]], deletes: [],
                                     inserts: [["name": Cell("Carol")]], dialect: pg)
        XCTAssertEqual(steps.map(\.expectedRows), [2, 1])
    }

    func testIdenticalKeylessRowsShareOneStatement() {
        let source = EditSource(schema: "public", table: "logs", primaryKeys: [], autoIncrementColumns: [])
        let twins = result([("a", "INTEGER"), ("b", "text")], [["1", "x"], ["1", "x"]])
        let steps = RowEditSQL.steps(source: source, result: twins, edits: [:], deletes: [0, 1], inserts: [],
                                     dialect: pg)
        XCTAssertEqual(steps, [TransactionStep(
            sql: #"DELETE FROM "public"."logs" WHERE "a" = 1 AND "b" = 'x';"#, expectedRows: 2)])
    }

    func testTypesWithoutEqualityAreComparedAsText() {
        let source = EditSource(schema: "s", table: "t", primaryKeys: [], autoIncrementColumns: [])
        let row = result([("j", "json"), ("n", "text")], [["{}", nil]])
        func clause(_ dialect: any SQLDialect) -> String {
            RowEditSQL.statements(source: source, result: row, edits: [:], deletes: [0], inserts: [], dialect: dialect)[0]
        }
        XCTAssertEqual(clause(pg), #"DELETE FROM "s"."t" WHERE "j"::text = '{}' AND "n" IS NULL;"#)
        XCTAssertEqual(clause(MySQLDialect()), "DELETE FROM `s`.`t` WHERE CAST(`j` AS CHAR) = '{}' AND `n` IS NULL;")
    }

    // MARK: Literals

    func testBackslashesAreEscapedWhereTheEngineReadsThem() {
        let edits: [Int: [String: String?]] = [0: ["name": #"C:\new\"#]]
        func update(_ dialect: any SQLDialect) -> String {
            RowEditSQL.statements(source: users, result: usersResult(), edits: edits, deletes: [], inserts: [],
                                  dialect: dialect)[0]
        }
        XCTAssertTrue(update(pg).contains(#"'C:\new\'"#))
        XCTAssertTrue(update(MySQLDialect()).contains(#"'C:\\new\\'"#))
        XCTAssertTrue(update(MariaDBDialect()).contains(#"'C:\\new\\'"#))
        var plain = SQLSyntax.mysql
        plain.backslashEscapes = false
        XCTAssertTrue(update(MySQLDialect(syntax: plain)).contains(#"'C:\new\'"#))
    }

    func testBinaryValuesBecomeHexLiterals() {
        XCTAssertEqual(SQLTypes.literal("0x0aFF", typeName: "varbinary", dialect: MySQLDialect()), "X'0aFF'")
        XCTAssertEqual(SQLTypes.literal("0x0aff", typeName: "BLOB", dialect: SQLiteDialect()), "X'0aff'")
        XCTAssertEqual(SQLTypes.literal("0x0aff", typeName: "varchar", dialect: MySQLDialect()), "'0x0aff'")
        XCTAssertEqual(SQLTypes.literal("0x'; DROP", typeName: "blob", dialect: MySQLDialect()), "'0x''; DROP'")
        XCTAssertEqual(SQLTypes.literal("5", typeName: "bit", dialect: MySQLDialect()), "5")
    }

    // MARK: Data-view SQL

    func testDataViewSelectFoldsFilterSortLimit() {
        let sql = DataViewSQL.select(
            schema: "public", table: "users", filter: "active = true",
            sortOrder: [.init(column: "id", ascending: true)],
            limit: 100, offset: 200, unlimited: false, dialect: pg)
        XCTAssertEqual(sql, #"SELECT * FROM "public"."users" WHERE active = true ORDER BY "id" ASC LIMIT 100 OFFSET 200"#)
    }

    func testDataViewUnlimitedDropsPaging() {
        let sql = DataViewSQL.select(schema: "public", table: "users", filter: "",
                                     sortOrder: [], limit: 100, offset: nil,
                                     unlimited: true, dialect: pg)
        XCTAssertEqual(sql, #"SELECT * FROM "public"."users""#)
    }

    func testRewriteOrderByReplacesExisting() {
        let sql = DataViewSQL.rewriteOrderBy("SELECT * FROM t ORDER BY x LIMIT 10",
                                             sortOrder: [.init(column: "id", ascending: false)], dialect: pg)
        XCTAssertEqual(sql, #"SELECT * FROM t ORDER BY "id" DESC LIMIT 10"#)
    }

    func testRewriteOrderByRemovesWhenEmpty() {
        let sql = DataViewSQL.rewriteOrderBy("SELECT * FROM t ORDER BY x", sortOrder: [], dialect: pg)
        XCTAssertEqual(sql, "SELECT * FROM t")
    }

    func testRewriteOrderByIgnoresKeywordInsideStringLiteral() {
        // `limit` inside the literal must not be treated as a LIMIT clause.
        let sql = DataViewSQL.rewriteOrderBy("SELECT * FROM t WHERE note = 'a limit b'",
                                             sortOrder: [.init(column: "id", ascending: true)], dialect: pg)
        XCTAssertEqual(sql, #"SELECT * FROM t WHERE note = 'a limit b' ORDER BY "id" ASC"#)
    }

    func testRewriteOrderByLeavesSubqueriesAndWindowsAlone() {
        let sort = [DataViewSQL.SortKey(column: "id", ascending: true)]
        XCTAssertEqual(
            DataViewSQL.rewriteOrderBy("SELECT * FROM (SELECT * FROM t ORDER BY x LIMIT 3) s", sortOrder: sort, dialect: pg),
            #"SELECT * FROM (SELECT * FROM t ORDER BY x LIMIT 3) s ORDER BY "id" ASC"#)
        XCTAssertEqual(
            DataViewSQL.rewriteOrderBy("SELECT rank() OVER (ORDER BY x) FROM t;", sortOrder: sort, dialect: pg),
            #"SELECT rank() OVER (ORDER BY x) FROM t ORDER BY "id" ASC;"#)
        XCTAssertEqual(
            DataViewSQL.rewriteOrderBy("SELECT * FROM t -- all of it", sortOrder: sort, dialect: pg),
            #"SELECT * FROM t ORDER BY "id" ASC -- all of it"#)
    }

    func testFilterEndingInACommentKeepsTheLimit() {
        let sql = DataViewSQL.select(schema: "public", table: "users", filter: "id > 1; -- mine", sortOrder: [],
                                     limit: 10, offset: nil, unlimited: false, dialect: pg)
        XCTAssertEqual(sql, #"SELECT * FROM "public"."users" WHERE id > 1 LIMIT 10"#)
    }

    func testPagesAreCutFromOneTotalOrder() {
        func page(_ sort: [DataViewSQL.SortKey]) -> String {
            DataViewSQL.select(schema: "s", table: "t", filter: "", sortOrder: sort, limit: 2, offset: 4,
                               tieBreakers: ["id", "part"], unlimited: false, dialect: pg)
        }
        XCTAssertEqual(page([]), #"SELECT * FROM "s"."t" ORDER BY "id", "part" LIMIT 2 OFFSET 4"#)
        XCTAssertEqual(page([.init(column: "name", ascending: false), .init(column: "id", ascending: false)]),
                       #"SELECT * FROM "s"."t" ORDER BY "name" DESC, "id" DESC, "part" LIMIT 2 OFFSET 4"#)
    }

    // MARK: New rows

    /// A NULL that was asked for must not turn into the column's default.
    func testInsertWritesNullsThatWereSet() {
        let columns = [ColumnDescriptor(name: "id", typeName: "int4"), ColumnDescriptor(name: "name", typeName: "text"),
                       ColumnDescriptor(name: "state", typeName: "text")]
        let source = EditSource(schema: "public", table: "t", primaryKeys: ["id"], autoIncrementColumns: ["id"])
        let result = QueryResult(columns: columns, rows: [["1", "a", nil].map { Cell($0) }])
        let copied = RowEditSQL.copiedValues(of: result.rows[0], edits: ["name": "b"], columns: columns, source: source)
        XCTAssertEqual(copied, ["name": Cell("b"), "state": .null])
        XCTAssertEqual(RowEditSQL.copiedValues(of: result.rows[0], edits: ["name": nil], columns: columns, source: source),
                       ["name": .null, "state": .null])
        XCTAssertEqual(
            RowEditSQL.statements(source: source, result: result, edits: [:], deletes: [],
                                  inserts: [copied, ["name": Cell("")]], dialect: PostgresDialect()),
            [#"INSERT INTO "public"."t" ("name", "state") VALUES ('b', NULL);"#,
             #"INSERT INTO "public"."t" ("name") VALUES ('');"#])
    }

    /// Passing through a cell without typing used to store the word NULL, or an empty text
    /// in place of a default.
    func testLeavingACellAsItWasRecordsNothing() {
        XCTAssertNil(RowEditSQL.typed("NULL", over: .null))
        XCTAssertNil(RowEditSQL.typed("", over: nil))
        XCTAssertNil(RowEditSQL.typed("a", over: Cell("a")))
        XCTAssertEqual(RowEditSQL.typed("", over: Cell("a")), Cell(""))
        XCTAssertEqual(RowEditSQL.typed("", over: .null), Cell(""))
        XCTAssertEqual(RowEditSQL.typed("NULL", over: Cell("a")), Cell("NULL"))
    }
}
