import XCTest
@testable import DBKit

final class SQLSessionStateTests: XCTestCase {

    private func state(after statements: String..., syntax: SQLSyntax = .postgres) -> SQLSessionState {
        var state = SQLSessionState()
        for statement in statements { state.succeeded(statement, syntax: syntax) }
        return state
    }

    func testTransactionFollowsTheStatements() {
        XCTAssertEqual(state(after: "BEGIN").transaction, .open)
        XCTAssertEqual(state(after: "/* go */ start transaction", "INSERT INTO t VALUES ('COMMIT')").transaction, .open)
        XCTAssertEqual(state(after: "BEGIN", "COMMIT").transaction, .none)
        XCTAssertEqual(state(after: "BEGIN", "ROLLBACK TO SAVEPOINT s").transaction, .open)
        XCTAssertEqual(state(after: "BEGIN", "COMMIT AND CHAIN").transaction, .open)
        XCTAssertEqual(state(after: "BEGIN", "COMMIT AND NO CHAIN").transaction, .none)
        XCTAssertEqual(state(after: "BEGIN", "PREPARE TRANSACTION 'x'").transaction, .none)
        XCTAssertEqual(state(after: "COMMIT PREPARED 'x'").transaction, .none)
    }

    func testErrorFailsOnlyAnOpenTransaction() {
        var state = SQLSessionState()
        state.rejected()
        XCTAssertEqual(state.transaction, .none)
        state.succeeded("BEGIN", syntax: .postgres)
        state.rejected()
        XCTAssertEqual(state.transaction, .failed)
        state.succeeded("ROLLBACK", syntax: .postgres)
        XCTAssertEqual(state.transaction, .none)
    }

    func testWhatWouldBeLostWithTheConnection() {
        for sql in ["SET search_path = a", "CREATE TEMP TABLE t (id int)", "CREATE GLOBAL TEMPORARY TABLE t (id int)",
                    "PREPARE p AS SELECT 1", "LISTEN changes", "SELECT set_config('a.b', 'c', false)"] {
            XCTAssertFalse(state(after: sql).isDisposable, sql)
        }
        for sql in ["SELECT 1", "CREATE TABLE temp (id int)", "SET LOCAL work_mem = '1GB'", "UPDATE t SET a = 1", ""] {
            XCTAssertTrue(state(after: sql).isDisposable, sql)
        }
        XCTAssertTrue(state(after: "SET search_path = a", "DISCARD ALL").isDisposable)
        XCTAssertFalse(state(after: "SELECT @n := 1", syntax: .mysql).isDisposable)
        XCTAssertFalse(state(after: "SELECT 1 INTO @n", syntax: .mysql).isDisposable)
        XCTAssertFalse(state(after: "USE other", syntax: .mysql).isDisposable)
        XCTAssertTrue(state(after: "LOAD DATA INFILE 'x' INTO TABLE t", syntax: .mysql).isDisposable)
        XCTAssertFalse(state(after: "PRAGMA foreign_keys = OFF", syntax: .sqlite).isDisposable)
        XCTAssertTrue(state(after: "PRAGMA table_info(t)", syntax: .sqlite).isDisposable)
    }
}
