import XCTest
@testable import DBKit

final class SQLTextTests: XCTestCase {

    // MARK: Inside string literal (suppresses autocomplete inside values)

    func testOutsideStringLiteral() {
        XCTAssertFalse(SQLText.isInsideStringLiteral("name LIKE ", syntax: .postgres))
        XCTAssertFalse(SQLText.isInsideStringLiteral("id = 5 AND status", syntax: .postgres))
        XCTAssertFalse(SQLText.isInsideStringLiteral("name = 'done' AND x", syntax: .postgres))   // closed string
    }

    func testInsideStringLiteral() {
        XCTAssertTrue(SQLText.isInsideStringLiteral("name LIKE 'Li", syntax: .postgres))          // open quote
        XCTAssertTrue(SQLText.isInsideStringLiteral("a = 'foo' OR b = 'ba", syntax: .postgres))   // second open quote
    }

    // MARK: Case-only change (rejects auto-capitalization)

    func testRejectsCaseOnlyCapitalization() {
        // "li" auto-corrected to "Li" must be flagged as a case-only change.
        XCTAssertTrue(SQLText.isCaseOnlyChange(from: "li", to: "Li"))
        XCTAssertTrue(SQLText.isCaseOnlyChange(from: "l", to: "L"))
        XCTAssertTrue(SQLText.isCaseOnlyChange(from: "select", to: "SELECT"))
    }

    func testAllowsRealEdits() {
        XCTAssertFalse(SQLText.isCaseOnlyChange(from: "li", to: "like"))   // different letters
        XCTAssertFalse(SQLText.isCaseOnlyChange(from: "li", to: "li"))     // unchanged
        XCTAssertFalse(SQLText.isCaseOnlyChange(from: "", to: "L"))        // fresh insertion
        XCTAssertFalse(SQLText.isCaseOnlyChange(from: "abc", to: "abcd"))  // added char
    }

    // MARK: Completion matching

    func testIdentifierRange() {
        // "SELECT na|" → the word "na" ending at the caret.
        let text = "SELECT na"
        let range = SQLText.identifierRange(in: text, caret: text.count)
        XCTAssertEqual((text as NSString).substring(with: range), "na")

        // Caret right after a dot → empty (nothing to replace yet).
        let dotted = "public."
        XCTAssertEqual(SQLText.identifierRange(in: dotted, caret: dotted.count).length, 0)

        // Caret after a space → empty.
        XCTAssertEqual(SQLText.identifierRange(in: "a ", caret: 2).length, 0)
    }

    func testIsDML() {
        XCTAssertTrue(SQLText.isDML("UPDATE t SET a = 1 WHERE id = 2", syntax: .postgres))
        XCTAssertTrue(SQLText.isDML("  insert into t values (1)", syntax: .postgres))
        XCTAssertTrue(SQLText.isDML("DELETE FROM t", syntax: .postgres))
        XCTAssertTrue(SQLText.isDML("-- a comment\nUPDATE t SET a = 1", syntax: .postgres))
        // RETURNING makes it row-returning, so not a plain command.
        XCTAssertFalse(SQLText.isDML("INSERT INTO t VALUES (1) RETURNING id", syntax: .postgres))
        XCTAssertFalse(SQLText.isDML("SELECT * FROM t", syntax: .postgres))
        XCTAssertFalse(SQLText.isDML("CREATE TABLE t (id int)", syntax: .postgres))
    }

    func testLeadingKeyword() {
        XCTAssertEqual(SQLText.leadingKeyword("  select 1", syntax: .postgres), "SELECT")
        XCTAssertEqual(SQLText.leadingKeyword("/* c */ update t set a=1", syntax: .postgres), "UPDATE")
    }

    func testCompletions() {
        let pool = ["id", "name", "created_at", "LIKE", "IN"]
        XCTAssertEqual(SQLText.completions(for: "na", in: pool), ["name"])
        XCTAssertEqual(SQLText.completions(for: "i", in: pool), ["id", "IN"])
        XCTAssertEqual(SQLText.completions(for: "", in: pool), [])         // no partial → nothing
        XCTAssertEqual(SQLText.completions(for: "name", in: pool), [])     // exact match excluded
    }

    func testWriteBehindACTEIsDML() {
        XCTAssertTrue(SQLText.isDML("WITH old AS (SELECT 1) DELETE FROM t", syntax: .postgres))
        XCTAssertFalse(SQLText.isDML("WITH d AS (DELETE FROM t RETURNING id) SELECT * FROM d", syntax: .postgres))
    }

    func testReadsAreRecognisedBehindACTE() {
        for sql in ["SELECT 1", "  with x as (select 1) select * from x", "VALUES (1)", "/* c */ select 1"] {
            XCTAssertTrue(SQLText.isRead(sql, syntax: .postgres), sql)
        }
        for sql in ["INSERT INTO t VALUES (1)", "WITH x AS (SELECT 1) UPDATE t SET a = 1", "SHOW TABLES"] {
            XCTAssertFalse(SQLText.isRead(sql, syntax: .postgres), sql)
        }
    }

    /// A plain read may be cancelled half way; anything with an effect may not.
    func testPlainReadHasNoSideEffects() {
        for sql in ["SELECT * FROM t WHERE a IN (1, 2)", "SELECT count(*), max(id) FROM t",
                    "WITH x AS (SELECT 1) SELECT * FROM x"] {
            XCTAssertTrue(SQLText.isPlainRead(sql, syntax: .postgres), sql)
        }
        for sql in ["SELECT nextval('s')", "SELECT * FROM t FOR UPDATE", "SELECT * INTO b FROM t",
                    "SELECT my_function(id) FROM t", "SELECT \"count\"(1), wipe() FROM t",
                    "WITH d AS (DELETE FROM t RETURNING 1) SELECT * FROM d", "DELETE FROM t"] {
            XCTAssertFalse(SQLText.isPlainRead(sql, syntax: .postgres), sql)
        }
    }

    func testTerminatorAndTrailingCommentAreDropped() {
        XCTAssertEqual(SQLText.withoutTerminator("SELECT ';' ; -- done", syntax: .postgres), "SELECT ';'")
    }

    func testReplacingNeedsExactlyOneOccurrence() {
        XCTAssertEqual(SQLText.replacing("SELECT 1", with: "SELECT 2", in: "BEGIN; SELECT 1;"), "BEGIN; SELECT 2;")
        XCTAssertNil(SQLText.replacing("SELECT 1", with: "x", in: "SELECT 1; SELECT 1"))
        XCTAssertNil(SQLText.replacing("SELECT 3", with: "x", in: "SELECT 1"))
        XCTAssertNil(SQLText.replacing("", with: "x", in: "SELECT 1"))
    }
}
