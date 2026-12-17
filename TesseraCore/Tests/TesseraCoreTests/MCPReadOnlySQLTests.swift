import XCTest
@testable import DBKit

final class MCPSQLPolicyTests: XCTestCase {

    private func access(_ sql: String, _ engine: DatabaseKind = .postgres) throws -> MCPSQLPolicy.Access {
        try MCPSQLPolicy.classify(sql, engine: engine).access
    }

    func testPlainReadsAreReadOnly() throws {
        XCTAssertEqual(try access("SELECT * FROM customers LIMIT 10"), .readOnly)
        XCTAssertEqual(try access("select id, name from t where id = 3;"), .readOnly)
        XCTAssertEqual(try access("EXPLAIN SELECT 1"), .readOnly)
        XCTAssertEqual(try access("SHOW TABLES"), .readOnly)
        XCTAssertEqual(try access("WITH x AS (SELECT 1) SELECT * FROM x"), .readOnly)
    }

    func testWritesAreClassifiedAsWrite() throws {
        for sql in ["INSERT INTO t VALUES (1)", "UPDATE t SET a = 1", "DELETE FROM t",
                    "DROP TABLE t", "TRUNCATE t", "ALTER TABLE t ADD COLUMN a int",
                    "CREATE TABLE t (a int)", "GRANT ALL ON t TO x"] {
            XCTAssertEqual(try access(sql), .write, "should need approval: \(sql)")
        }
    }

    func testDataModifyingCTECountsAsWrite() throws {
        XCTAssertEqual(try access("WITH x AS (DELETE FROM t RETURNING *) SELECT * FROM x"), .write)
    }

    func testSelectIntoAndOutfileCountAsWrite() throws {
        // Both create objects / write files despite starting with SELECT.
        XCTAssertEqual(try access("SELECT * INTO backup FROM t"), .write)
        XCTAssertEqual(try access("SELECT * FROM t INTO OUTFILE '/tmp/x'"), .write)
    }

    func testMultipleStatementsAreRefused() {
        XCTAssertThrowsError(try MCPSQLPolicy.classify("SELECT 1; DROP TABLE t;", engine: .postgres))
        XCTAssertThrowsError(try MCPSQLPolicy.classify("SELECT 1; SELECT 2", engine: .postgres))
    }

    func testKeywordsInsideStringsAndCommentsAreIgnored() throws {
        XCTAssertEqual(try access("SELECT 'DELETE FROM everything' AS note"), .readOnly)
        XCTAssertEqual(try access("SELECT * FROM t -- DROP TABLE t"), .readOnly)
    }

    func testColumnNamesResemblingKeywordsStayReadOnly() throws {
        XCTAssertEqual(try access("SELECT created_at, updated_at FROM t"), .readOnly)
    }

    func testEmptyIsRefused() {
        XCTAssertThrowsError(try MCPSQLPolicy.classify("   ", engine: .postgres))
    }

    func testIsReadOnlyConvenience() {
        XCTAssertTrue(MCPSQLPolicy.isReadOnly("SELECT 1", engine: .postgres))
        XCTAssertFalse(MCPSQLPolicy.isReadOnly("DELETE FROM t", engine: .postgres))
        XCTAssertFalse(MCPSQLPolicy.isReadOnly("SELECT 1; SELECT 2", engine: .postgres))
    }

    /// Each hides the DELETE from a reader that gets one engine's quoting wrong.
    func testQuotingCannotHideAWrite() throws {
        for sql in ["WITH a AS (SELECT $$'$$), d AS (DELETE FROM mcp RETURNING 1) SELECT * FROM d",
                    #"WITH a AS (SELECT E'\''), d AS (DELETE FROM mcp RETURNING '') SELECT * FROM d"#,
                    "WITH a AS (SELECT 1 AS \"'\"), d AS (DELETE FROM mcp RETURNING '') SELECT * FROM d"] {
            XCTAssertNotEqual(try? access(sql), .readOnly, sql)
        }
        for sql in ["SELECT 1 /*! INTO OUTFILE '/tmp/x' */", "SELECT 1--1 INTO OUTFILE '/tmp/x'",
                    #"SELECT '\'', 1 INTO OUTFILE '/tmp/x'"#] {
            XCTAssertNotEqual(try? access(sql, .mysql), .readOnly, sql)
            XCTAssertNotEqual(try? access(sql, .mariadb), .readOnly, sql)
        }
    }

    func testFunctionsWithSideEffectsCountAsWrite() throws {
        for sql in ["SELECT pg_terminate_backend(1)", "SELECT setval('s', 1)", "SELECT lo_unlink(1)"] {
            XCTAssertEqual(try access(sql), .write, sql)
        }
    }

    /// A read-only session is a transaction; nothing may end it.
    func testTransactionControlIsRefused() {
        for sql in ["COMMIT", "BEGIN", "ROLLBACK", "START TRANSACTION READ WRITE"] {
            XCTAssertThrowsError(try access(sql), sql)
        }
    }

    func testRedisAllowsOnlyKnownReads() throws {
        for command in ["GET a", "hgetall user:1", "SCAN 0 MATCH a*", "TTL a"] {
            XCTAssertEqual(try access(command, .redis), .readOnly, command)
        }
        for command in ["SET a 1", "DEL a", "FLUSHALL", "EVAL \"return 1\" 0", "CONFIG SET dir /tmp"] {
            XCTAssertNotEqual(try? access(command, .redis), .readOnly, command)
        }
    }

    /// Under another delimiter a lone `;` is a statement, which read on its own has no code.
    func testStatementWithoutCodeIsRefused() {
        for engine in [DatabaseKind.mysql, .mariadb, .postgres, .sqlite] {
            XCTAssertThrowsError(try access("DELIMITER //\n;\n//", engine))
        }
        XCTAssertTrue(DatabaseKind.mysql.consolePipeline.mayWrite(";"))
    }

    func testEscapedNamesCannotHideAFunction() throws {
        XCTAssertEqual(try access(#"SELECT U&"\0064blink_exec"('', 'DELETE FROM t')"#), .write)
        XCTAssertEqual(try access(#"SELECT u&"d!0061ta" UESCAPE '!' FROM t"#), .write)
        XCTAssertEqual(try access(#"SELECT u & "flags" FROM t"#), .readOnly)
    }
}
