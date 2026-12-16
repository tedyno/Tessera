import XCTest
@testable import DBKit

final class SQLStatementsTests: XCTestCase {

    private func statement(_ sql: String, cursor: Int) -> String? {
        if case .statement(let s) = SQLStatements.resolve(sql: sql, cursor: cursor, syntax: .postgres) { return s }
        return nil
    }

    func testCursorAfterLastSemicolonRunsLastStatement() {
        let sql = "SELECT * FROM t LIMIT 2;\nSELECT * FROM t LIMIT 200;"
        // Cursor at the very end, past the final ';'.
        XCTAssertEqual(statement(sql, cursor: sql.count), "SELECT * FROM t LIMIT 200")
    }

    func testCursorRightAfterFirstSemicolonRunsFirst() {
        let sql = "SELECT 1;\nSELECT 2;"
        let afterFirst = (sql as NSString).range(of: ";").location + 1
        XCTAssertEqual(statement(sql, cursor: afterFirst), "SELECT 1")
    }

    func testCursorInsideSecondStatement() {
        let sql = "SELECT 1;\nSELECT 2;"
        let inSecond = (sql as NSString).range(of: "SELECT 2").location + 3
        XCTAssertEqual(statement(sql, cursor: inSecond), "SELECT 2")
    }

    func testSingleStatementNoSemicolon() {
        let sql = "SELECT 42"
        XCTAssertEqual(statement(sql, cursor: sql.count), "SELECT 42")
    }

    func testSingleStatementCursorAfterSemicolon() {
        let sql = "SELECT 42;"
        XCTAssertEqual(statement(sql, cursor: sql.count), "SELECT 42")
    }

    func testSemicolonInsideStringIsNotASplit() {
        let sql = "SELECT 'a;b' AS x;"
        XCTAssertEqual(statement(sql, cursor: sql.count), "SELECT 'a;b' AS x")
    }

    func testSubselectIsAmbiguous() {
        let sql = "SELECT * FROM (SELECT id FROM t) sub"
        let inside = (sql as NSString).range(of: "id").location
        if case .ambiguous(let choice) = SQLStatements.resolve(sql: sql, cursor: inside, syntax: .postgres) {
            XCTAssertEqual(choice.subselect, "SELECT id FROM t")
        } else {
            XCTFail("expected ambiguous subselect")
        }
    }
}

/// The editor computes the split once per edit and resolves the caret against it,
/// so it has to point at exactly what ⌘↩ would run.
final class SQLStatementOutlineTests: XCTestCase {
    private func highlighted(_ sql: String, at cursor: Int) -> String? {
        SQLStatements.outline(of: sql, syntax: .postgres).range(at: cursor)
            .map { (sql as NSString).substring(with: $0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func testCountsStatementsWithCode() {
        func count(_ sql: String) -> Int { SQLStatements.outline(of: sql, syntax: .postgres).statementCount }
        XCTAssertEqual(count("SELECT 1; SELECT 2"), 2)
        XCTAssertEqual(count("SELECT 1;\n-- nothing more"), 1)
        XCTAssertEqual(count("SELECT ';', 1 -- and; a comment\n; SELECT 2"), 2)
        XCTAssertEqual(count("SELECT 'it''s; fine'; SELECT 2"), 2)
        XCTAssertEqual(count(""), 0)
    }

    func testCursorJustAfterASemicolonBelongsToTheStatementThatEnded() {
        XCTAssertEqual(highlighted("SELECT 1; SELECT 2", at: 9), "SELECT 1")
        XCTAssertEqual(highlighted("SELECT 1;", at: 9), "SELECT 1")
        XCTAssertEqual(highlighted("SELECT 1;;", at: 10), "SELECT 1")
    }

    /// Offsets are what the text view indexes with, so a character outside the BMP
    /// has to count as the two UTF-16 units it really is.
    func testOffsetsAreUTF16NotCharacters() {
        let sql = "SELECT '🎉🎉🎉'; SELECT 2"
        let second = (sql as NSString).range(of: "SELECT 2").location
        XCTAssertEqual(highlighted(sql, at: second), "SELECT 2")
        XCTAssertEqual(SQLStatements.resolve(sql: sql, cursor: second, syntax: .postgres), .statement("SELECT 2"))
    }

    /// The highlight must name the statement ⌘↩ runs, for every caret position.
    func testAgreesWithTheRunTargetEverywhere() {
        let sql = "SELECT 'a;b' -- x;\r\n, 2; UPDATE t SET c = 1 WHERE id = 3;\n\nSELECT 4;\n\n"
        for cursor in 0...(sql as NSString).length {
            guard case .statement(let target) = SQLStatements.resolve(sql: sql, cursor: cursor, syntax: .postgres)
            else { XCTFail("ambiguous at \(cursor)"); continue }
            XCTAssertEqual(highlighted(sql, at: cursor), target, "cursor \(cursor)")
        }
    }

    /// With nothing of its own under the caret the run must not fall back to the
    /// whole editor, where a DELETE may be waiting.
    func testBlankLineAfterTheLastStatementRunsOnlyThat() {
        let sql = "DELETE FROM t;\nSELECT 1;\n\n"
        XCTAssertEqual(SQLStatements.resolve(sql: sql, cursor: (sql as NSString).length, syntax: .postgres),
                       .statement("SELECT 1"))
    }

    func testLineCommentEndsAtCRLF() {
        let sql = "-- note;\r\nSELECT 1; SELECT 2"
        XCTAssertEqual(SQLStatements.outline(of: sql, syntax: .postgres).statementCount, 2)
    }
}
