import XCTest
@testable import DBKit

final class SQLAutoQuoteTests: XCTestCase {

    /// users(id int, name text, email text, status text, note text,
    ///       created_at timestamp, zip text)
    private var scope: SQLAutoQuote.Scope {
        SQLAutoQuote.Scope(table: SchemaTable(name: "users", columns: [
            SchemaColumn(name: "id", dataType: "integer", isPrimaryKey: true),
            SchemaColumn(name: "name", dataType: "text"),
            SchemaColumn(name: "email", dataType: "text"),
            SchemaColumn(name: "status", dataType: "text"),
            SchemaColumn(name: "note", dataType: "text"),
            SchemaColumn(name: "created_at", dataType: "timestamp"),
            SchemaColumn(name: "zip", dataType: "text"),
        ]))
    }

    private func quoted(_ sql: String) -> String {
        SQLAutoQuote.quoted(sql, scope: scope, dialect: PostgresDialect())
    }

    // MARK: Quoting

    func testQuotesBareWord() {
        XCTAssertEqual(quoted("name = John"), "name = 'John'")
    }

    func testQuotesEmailishValue() {
        XCTAssertEqual(quoted("email = foo@bar.com"), "email = 'foo@bar.com'")
    }

    func testQuotesMultiWordValueUpToBoundary() {
        XCTAssertEqual(quoted("name = John Doe AND id = 5"),
                       "name = 'John Doe' AND id = 5")
    }

    func testQuotesLikePattern() {
        XCTAssertEqual(quoted("name LIKE %jo%"), "name LIKE '%jo%'")
        XCTAssertEqual(quoted("name NOT ILIKE %jo%"), "name NOT ILIKE '%jo%'")
    }

    func testQuotesDateAgainstTimestampColumn() {
        XCTAssertEqual(quoted("created_at >= 2026-01-01"),
                       "created_at >= '2026-01-01'")
        XCTAssertEqual(quoted("created_at >= 2026-01-01 10:30:00"),
                       "created_at >= '2026-01-01 10:30:00'")
    }

    func testQuotesInListElements() {
        XCTAssertEqual(quoted("status IN (open, closed)"),
                       "status IN ('open', 'closed')")
        XCTAssertEqual(quoted("status IN ('open', closed)"),
                       "status IN ('open', 'closed')")
        XCTAssertEqual(quoted("status NOT IN (open)"), "status NOT IN ('open')")
    }

    func testQuotesBetweenBounds() {
        XCTAssertEqual(quoted("created_at BETWEEN 2026-01-01 AND 2026-02-01"),
                       "created_at BETWEEN '2026-01-01' AND '2026-02-01'")
    }

    func testQuotesQualifiedColumn() {
        XCTAssertEqual(quoted("users.name = John"), "users.name = 'John'")
        XCTAssertEqual(quoted("\"users\".\"name\" = John"), "\"users\".\"name\" = 'John'")
    }

    func testConvertsMisquotedDoubleQuotedString() {
        XCTAssertEqual(quoted("name = \"John\""), "name = 'John'")
    }

    func testEscapesEmbeddedQuote() {
        XCTAssertEqual(quoted("name = O'Brien AND id = 1"), "name = O'Brien AND id = 1",
                       "a span containing a quote is left alone — part is already a literal")
        XCTAssertEqual(quoted("name = John\u{2019}s"), "name = 'John\u{2019}s'")
    }

    // MARK: Left alone

    func testLeavesNumericColumnAlone() {
        XCTAssertEqual(quoted("id = 42"), "id = 42")
        XCTAssertEqual(quoted("id = abc"), "id = abc")
    }

    func testLeavesPlainNumberAlone() {
        // Conservative: a numeric literal against a text column may be intended.
        XCTAssertEqual(quoted("zip = 12345"), "zip = 12345")
    }

    func testLeavesQuotedValueAlone() {
        XCTAssertEqual(quoted("name = 'John'"), "name = 'John'")
    }

    func testLeavesKeywordsAlone() {
        XCTAssertEqual(quoted("name IS NULL"), "name IS NULL")
        XCTAssertEqual(quoted("status = NULL"), "status = NULL")
        XCTAssertEqual(quoted("status = true"), "status = true")
        XCTAssertEqual(quoted("created_at >= CURRENT_DATE"), "created_at >= CURRENT_DATE")
        XCTAssertEqual(quoted("created_at >= INTERVAL '1 day'"),
                       "created_at >= INTERVAL '1 day'")
    }

    func testLeavesColumnComparisonAlone() {
        XCTAssertEqual(quoted("name = email"), "name = email")
        XCTAssertEqual(quoted("name = users.email"), "name = users.email")
    }

    func testLeavesFunctionCallAlone() {
        XCTAssertEqual(quoted("created_at >= NOW()"), "created_at >= NOW()")
        XCTAssertEqual(quoted("name = lower(email)"), "name = lower(email)")
    }

    func testLeavesParametersAlone() {
        XCTAssertEqual(quoted("name = $1"), "name = $1")
        XCTAssertEqual(quoted("name = :name"), "name = :name")
        XCTAssertEqual(quoted("name = ?"), "name = ?")
    }

    func testLeavesUnknownColumnAlone() {
        XCTAssertEqual(quoted("nickname = John"), "nickname = John")
    }

    func testLeavesSubqueryAlone() {
        XCTAssertEqual(quoted("status IN (SELECT status FROM archived)"),
                       "status IN (SELECT status FROM archived)")
        XCTAssertEqual(quoted("name = (SELECT max(name) FROM users)"),
                       "name = (SELECT max(name) FROM users)")
    }

    func testValueInsideExistingLiteralIsNotTouched() {
        XCTAssertEqual(quoted("note = 'a = b' AND name = John"),
                       "note = 'a = b' AND name = 'John'")
    }

    func testNonBMPLiteralKeepsLaterOffsetsAligned() {
        XCTAssertEqual(quoted("note = '😀😀' AND name = John"),
                       "note = '😀😀' AND name = 'John'")
    }

    func testDoubleQuotedColumnNameIsNotConverted() {
        XCTAssertEqual(quoted("name = \"email\""), "name = \"email\"")
    }

    // MARK: Full statements via the completion engine's scope

    private func statementScope(_ sql: String) -> SQLAutoQuote.Scope {
        let tree = DatabaseTree(databaseName: "app", schemas: [
            SchemaNamespace(name: "public", tables: [
                SchemaTable(name: "users", columns: [
                    SchemaColumn(name: "id", dataType: "integer", isPrimaryKey: true),
                    SchemaColumn(name: "name", dataType: "text"),
                ]),
                SchemaTable(name: "orders", columns: [
                    SchemaColumn(name: "user_id", dataType: "integer"),
                    SchemaColumn(name: "state", dataType: "text"),
                ]),
            ]),
        ])
        return SQLCompletionEngine(schema: tree, engine: .postgres).statementScope(sql)
    }

    func testStatementWhereIsQuoted() {
        let sql = "SELECT * FROM users WHERE name = John"
        XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()),
                       "SELECT * FROM users WHERE name = 'John'")
    }

    func testStatementAliasedComparisonIsQuoted() {
        let sql = "SELECT * FROM users u JOIN orders o ON o.user_id = u.id WHERE o.state = open"
        XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()),
                       "SELECT * FROM users u JOIN orders o ON o.user_id = u.id WHERE o.state = 'open'")
    }

    func testStatementJoinConditionIsNotTouched() {
        let sql = "SELECT * FROM users u JOIN orders o ON o.user_id = u.id"
        XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()), sql)
    }

    func testWritesAreNeverTouched() {
        assertRunsAsTyped([
            "UPDATE users SET name = John WHERE id = 3",
            "UPDATE users SET name = column_added_since_schema_load",
            "DELETE FROM users WHERE name = John",
            "INSERT INTO users (id) VALUES (1) ON CONFLICT (id) DO UPDATE SET name = John",
            "REPLACE INTO users SELECT * FROM users WHERE name = John",
            "EXPLAIN ANALYZE UPDATE users SET name = John",
            "EXPLAIN ANALYZE DELETE FROM users WHERE name = John",
            "SELECT * INTO users FROM users WHERE name = John",
            "/* note */ update users set name = John",
        ])
    }

    func testStatementOutsideScopeIsUntouched() {
        let sql = "SELECT * FROM unknown_table WHERE name = John"
        XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()), sql)
    }

    // MARK: Valid statements must reach the server exactly as typed

    private func assertRunsAsTyped(_ statements: [String], line: UInt = #line) {
        for sql in statements {
            XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()), sql, line: line)
        }
    }

    func testStatementQualifiedReferencesAreNotTouched() {
        assertRunsAsTyped([
            "INSERT INTO users (id, name) VALUES (1, 'A') ON CONFLICT (id) DO UPDATE SET name = excluded.name",
            "INSERT INTO users (id, name) VALUES (1, 'A') ON CONFLICT (id) DO UPDATE SET name = excluded.name::text",
            "SELECT * FROM users WHERE name = missing.name",
            "SELECT * FROM users WHERE name = \"v\".\"name\"",
            "SELECT * FROM users WHERE name = `v`.`name`",
            "SELECT * FROM users WHERE name = app.full_name(id)",
            "SELECT * FROM users WHERE name IN (v.name)",
            "SELECT * FROM users WHERE name BETWEEN v.name AND v.name",
        ])
    }

    func testStatementWithDerivedTableIsNotTouched() {
        assertRunsAsTyped([
            "UPDATE users u SET name = v.name FROM (VALUES (1, 'A')) AS v(id, name) WHERE u.id = v.id",
            "UPDATE users u SET name = novy FROM (VALUES (1, 'A')) AS v(id, novy) WHERE u.id = v.id",
            "SELECT * FROM users u, LATERAL (SELECT 'A' AS name) v WHERE u.name = v.name",
            "SELECT * FROM users u JOIN (SELECT 'A' AS novy) v ON u.name = novy",
            "SELECT * FROM users u JOIN orders o ON o.user_id = u.id, (SELECT 'A' AS novy) v WHERE u.name = novy",
            "SELECT * FROM users u, unnest($1) novy WHERE u.name = novy",
            "DELETE FROM users USING (SELECT 'A' AS novy) v WHERE name = novy",
            "INSERT INTO users (id, name) VALUES (1, 'A') AS new(i, n) ON DUPLICATE KEY UPDATE name = n",
        ])
    }

    func testStatementWithUnknownTableIsNotTouched() {
        assertRunsAsTyped([
            "SELECT * FROM users u JOIN unknown_table x ON u.name = x.name",
            "SELECT * FROM users u JOIN unknown_table x ON u.name = nickname",
            "SELECT * FROM users u, unknown_table x WHERE u.name = nickname",
            "SELECT * FROM orders o JOIN other.users u ON o.state = nickname",
        ])
    }

    func testStatementWithCTEIsNotTouched() {
        assertRunsAsTyped([
            "WITH v AS (SELECT 1 AS id, 'A' AS name) UPDATE users u SET name = v.name FROM v WHERE u.id = v.id",
            "WITH v AS (SELECT 'A' AS novy) SELECT * FROM users u JOIN v ON u.name = novy",
        ])
    }

    func testRoutineBodyIsNotTouched() {
        assertRunsAsTyped([
            "CREATE FUNCTION f(p_name text) RETURNS void LANGUAGE sql AS $$ UPDATE users SET name = p_name $$",
            "DO $$ DECLARE v_name text; BEGIN UPDATE users SET name = v_name; END $$",
        ])
    }

    func testStatementExpressionsAreNotTouched() {
        assertRunsAsTyped([
            "SELECT * FROM users WHERE name = name || id",
            "SELECT * FROM users WHERE name = id::text",
            "SELECT * FROM users WHERE name = 5 * id",
            "SELECT * FROM users WHERE name = `name`",
            "SELECT * FROM users WHERE name = \"name\" || \"id\"",
            "SELECT * FROM users WHERE name = current_user",
            "SELECT * FROM users WHERE name = 0x4A6F",
            "SELECT * FROM users JOIN orders ON orders.user_id = users.id WHERE name = state",
        ])
    }

    func testStatementStillQuotesWhatCannotBeSQL() {
        let cases = [
            ("SELECT * FROM users WHERE name = foo@bar.com", "SELECT * FROM users WHERE name = 'foo@bar.com'"),
            ("SELECT * FROM users WHERE name = \"John\"", "SELECT * FROM users WHERE name = 'John'"),
            ("SELECT * FROM public.users AS u, orders WHERE u.name = John Doe",
             "SELECT * FROM public.users AS u, orders WHERE u.name = 'John Doe'"),
            ("SELECT * FROM users WHERE name IN (John, Jane)", "SELECT * FROM users WHERE name IN ('John', 'Jane')"),
            ("EXPLAIN SELECT * FROM users WHERE name = John", "EXPLAIN SELECT * FROM users WHERE name = 'John'"),
            ("SELECT * FROM users, orders WHERE state = open", "SELECT * FROM users, orders WHERE state = 'open'"),
            ("SELECT * FROM users JOIN orders USING (id) WHERE state = open FOR UPDATE",
             "SELECT * FROM users JOIN orders USING (id) WHERE state = 'open' FOR UPDATE"),
        ]
        for (sql, expected) in cases {
            XCTAssertEqual(SQLAutoQuote.quoted(sql, scope: statementScope(sql), dialect: PostgresDialect()), expected)
        }
    }

    func testFilterStillQuotesDottedText() {
        XCTAssertEqual(quoted("email = firma.cz"), "email = 'firma.cz'")
    }
}
