import XCTest
@testable import DBKit

final class SQLSafetyTests: XCTestCase {

    func testFlagsDeleteWithoutWhere() {
        let warnings = SQLSafety.warnings(in: "DELETE FROM customers;", syntax: .postgres)
        XCTAssertEqual(warnings.map(\.risk), [.deleteWithoutWhere])
    }

    func testAllowsDeleteWithWhere() {
        XCTAssertTrue(SQLSafety.warnings(in: "DELETE FROM customers WHERE id = 3;", syntax: .postgres).isEmpty)
    }

    func testFlagsUpdateWithoutWhere() {
        XCTAssertEqual(SQLSafety.warnings(in: "UPDATE t SET a = 1", syntax: .postgres).map(\.risk), [.updateWithoutWhere])
        XCTAssertTrue(SQLSafety.warnings(in: "UPDATE t SET a = 1 WHERE id = 2", syntax: .postgres).isEmpty)
    }

    func testFlagsDropAndTruncate() {
        XCTAssertEqual(SQLSafety.warnings(in: "DROP TABLE orders;", syntax: .postgres).map(\.risk), [.drop])
        XCTAssertEqual(SQLSafety.warnings(in: "TRUNCATE orders;", syntax: .postgres).map(\.risk), [.truncate])
        XCTAssertEqual(SQLSafety.warnings(in: "DROP DATABASE shop;", syntax: .postgres).map(\.risk), [.drop])
    }

    func testIgnoresCommentsAndStrings() {
        XCTAssertTrue(SQLSafety.warnings(in: "-- DROP TABLE orders\nSELECT 1;", syntax: .postgres).isEmpty)
        XCTAssertTrue(SQLSafety.warnings(in: "SELECT 'DELETE FROM everything';", syntax: .postgres).isEmpty)
        XCTAssertTrue(SQLSafety.warnings(in: "/* TRUNCATE t */ SELECT 1;", syntax: .postgres).isEmpty)
    }

    func testFindsWarningAmongSeveralStatements() {
        let sql = "SELECT 1; DELETE FROM logs; SELECT 2;"
        let warnings = SQLSafety.warnings(in: sql, syntax: .postgres)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertEqual(warnings.first?.statement, "DELETE FROM logs")
    }

    func testSelectIsSafe() {
        XCTAssertTrue(SQLSafety.warnings(in: "SELECT * FROM customers LIMIT 10;", syntax: .postgres).isEmpty)
    }

    private func risks(_ sql: String, _ syntax: SQLSyntax = .postgres) -> [SQLSafety.Risk] {
        SQLSafety.warnings(in: sql, syntax: syntax).map(\.risk)
    }

    func testFlagsAWriteBehindACTE() {
        XCTAssertEqual(risks("WITH old AS (SELECT 1 WHERE true) DELETE FROM t"), [.deleteWithoutWhere])
        XCTAssertEqual(risks("WITH d AS (DELETE FROM t RETURNING *) SELECT * FROM d WHERE id = 1"),
                       [.deleteWithoutWhere])
        XCTAssertEqual(risks("WITH old AS (SELECT 1) DELETE FROM t WHERE id IN (SELECT * FROM old)"), [])
    }

    /// EXPLAIN ANALYZE runs the statement; a plain EXPLAIN doesn't.
    func testLooksInsideADoBlock() {
        func risk(_ body: String) -> SQLSafety.Risk? {
            SQLSafety.warnings(in: "DO $$ \(body) $$;", syntax: .postgres).first?.risk
        }
        XCTAssertEqual(risk("BEGIN DELETE FROM t; END"), .deleteWithoutWhere)
        XCTAssertEqual(risk("DECLARE n int; BEGIN SELECT 1 INTO n; UPDATE t SET a = 1; END"), .updateWithoutWhere)
        XCTAssertEqual(risk("BEGIN IF n > 1 THEN TRUNCATE t; ELSE DROP TABLE t; END IF; END"), .truncate)
        XCTAssertEqual(risk("BEGIN FOR r IN SELECT 1 LOOP DROP TABLE t; END LOOP; END"), .drop)
        XCTAssertNil(risk("BEGIN DELETE FROM t WHERE id = 1; RAISE NOTICE 'DROP TABLE t'; END"))
        XCTAssertNil(risk("BEGIN"))
        // Creating a function runs nothing.
        XCTAssertEqual(SQLSafety.warnings(in: "CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$ BEGIN DELETE FROM t; END $$",
                                          syntax: .postgres), [])
    }

    func testExplainAnalyzeRunsTheStatement() {
        XCTAssertEqual(risks("EXPLAIN ANALYZE DELETE FROM t"), [.deleteWithoutWhere])
        XCTAssertEqual(risks("EXPLAIN (ANALYZE, BUFFERS) DELETE FROM t"), [.deleteWithoutWhere])
        XCTAssertEqual(risks("EXPLAIN DELETE FROM t"), [])
    }

    func testWhereOfASubqueryDoesNotLimitTheWrite() {
        XCTAssertEqual(risks("UPDATE t SET a = (SELECT b FROM u WHERE u.id = 1)"), [.updateWithoutWhere])
        XCTAssertEqual(risks("DELETE FROM t USING (SELECT 1 WHERE true) x"), [.deleteWithoutWhere])
    }

    func testFlagsEveryKindOfDrop() {
        XCTAssertEqual(risks("DROP MATERIALIZED VIEW v"), [.drop])
        XCTAssertEqual(risks("DROP FUNCTION f()"), [.drop])
        XCTAssertEqual(risks("ALTER TABLE t DROP COLUMN name"), [.dropColumn])
        XCTAssertEqual(risks("ALTER TABLE t ADD COLUMN name text"), [])
    }

    func testMySQLStringsAndMultiTableDelete() {
        XCTAssertEqual(risks(#"UPDATE t SET note = 'it\'s where'"#, .mysql), [.updateWithoutWhere])
        XCTAssertEqual(risks("DELETE users FROM users", .mysql), [.deleteWithoutWhere])
    }
}
