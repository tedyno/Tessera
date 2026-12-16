import XCTest
@testable import DBKit

final class SQLScriptTests: XCTestCase {

    func testSplitsSimpleStatements() {
        let sql = "SELECT 1; SELECT 2;\nSELECT 3"
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .postgres), ["SELECT 1", "SELECT 2", "SELECT 3"])
    }

    func testIgnoresTrailingEmpty() {
        XCTAssertEqual(SQLScript.statements(in: "SELECT 1;   ;\n", syntax: .postgres), ["SELECT 1"])
        XCTAssertEqual(SQLScript.statements(in: "", syntax: .postgres), [])
    }

    func testSemicolonInsideStringLiteral() {
        let sql = "INSERT INTO t VALUES ('a; b'); SELECT 1"
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .postgres), ["INSERT INTO t VALUES ('a; b')", "SELECT 1"])
    }

    func testEscapedQuoteInString() {
        let sql = "SELECT 'it''s; fine'; SELECT 2"
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .postgres), ["SELECT 'it''s; fine'", "SELECT 2"])
    }

    func testLineComment() {
        let sql = "SELECT 1; -- a; comment\nSELECT 2"
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .postgres), ["SELECT 1", "-- a; comment\nSELECT 2"])
    }

    func testBlockComment() {
        let sql = "SELECT 1 /* a; b */; SELECT 2"
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .postgres), ["SELECT 1 /* a; b */", "SELECT 2"])
    }

    func testDollarQuotedFunctionBody() {
        let sql = """
        CREATE FUNCTION f() RETURNS int AS $$
        BEGIN
            RETURN 1; -- semicolons inside stay together
        END;
        $$ LANGUAGE plpgsql;
        SELECT f()
        """
        let statements = SQLScript.statements(in: sql, syntax: .postgres)
        XCTAssertEqual(statements.count, 2)
        XCTAssertTrue(statements[0].contains("RETURN 1;"))
        XCTAssertTrue(statements[0].contains("END;"))
        XCTAssertEqual(statements[1], "SELECT f()")
    }

    func testNamedDollarTag() {
        let sql = "SELECT $body$ has ; inside $body$; SELECT 2"
        let statements = SQLScript.statements(in: sql, syntax: .postgres)
        XCTAssertEqual(statements.count, 2)
        XCTAssertTrue(statements[0].contains("has ; inside"))
    }

    func testCommentAfterTheLastStatementIsNotAStatement() {
        XCTAssertEqual(SQLScript.statements(in: "SELECT 1;\n-- the end\n", syntax: .postgres), ["SELECT 1"])
    }

    func testBackslashEscapesAQuoteOnlyWhereTheEngineSaysSo() {
        let sql = #"SELECT 'it\'s; fine'; SELECT 2"#
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .mysql), [#"SELECT 'it\'s; fine'"#, "SELECT 2"])
        XCTAssertEqual(SQLScript.statements(in: #"SELECT 'C:\'; SELECT 2"#, syntax: .postgres),
                       [#"SELECT 'C:\'"#, "SELECT 2"])
    }

    func testHashStartsACommentOnlyInMySQL() {
        XCTAssertEqual(SQLScript.statements(in: "SELECT 1 # a; b\n; SELECT 2", syntax: .mysql).count, 2)
        XCTAssertEqual(SQLScript.statements(in: "SELECT a #> b; SELECT 2", syntax: .postgres),
                       ["SELECT a #> b", "SELECT 2"])
    }

    func testDelimiterCommandKeepsARoutineWhole() {
        let sql = """
        DELIMITER //
        CREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END//
        DELIMITER ;
        CALL p();
        """
        XCTAssertEqual(SQLScript.statements(in: sql, syntax: .mysql),
                       ["CREATE PROCEDURE p() BEGIN SELECT 1; SELECT 2; END", "CALL p()"])
    }

    func testTriggerBodyStaysWholeWithoutADelimiter() {
        let sql = """
        CREATE TRIGGER audit AFTER INSERT ON t BEGIN
            INSERT INTO log VALUES (CASE WHEN new.id > 1 THEN 'a' ELSE 'b' END);
            DELETE FROM queue;
        END;
        SELECT 1;
        """
        let statements = SQLScript.statements(in: sql, syntax: .sqlite)
        XCTAssertEqual(statements.count, 2)
        XCTAssertTrue(statements[0].hasSuffix("END"))
    }

    /// `BEGIN` on its own opens a transaction, not a block.
    func testTransactionIsSplit() {
        XCTAssertEqual(SQLScript.statements(in: "BEGIN; DELETE FROM t; COMMIT;", syntax: .postgres),
                       ["BEGIN", "DELETE FROM t", "COMMIT"])
    }
}
