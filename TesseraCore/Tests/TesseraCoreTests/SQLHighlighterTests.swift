import XCTest
@testable import DBKit

final class SQLHighlighterTests: XCTestCase {
    private func spans(_ sql: String, _ kind: SQLHighlighter.Kind, syntax: SQLSyntax = .postgres,
                       in range: NSRange? = nil) -> [String] {
        let whole = NSRange(location: 0, length: (sql as NSString).length)
        return SQLHighlighter.spans(of: sql, in: range ?? whole, syntax: syntax)
            .filter { $0.kind == kind }.map { (sql as NSString).substring(with: $0.range) }
    }

    func testApostropheInACommentDoesNotOpenAString() {
        let sql = "SELECT 1; -- it's\nSELECT 'x'"
        XCTAssertEqual(spans(sql, .comment), ["-- it's"])
        XCTAssertEqual(spans(sql, .string), ["'x'"])
        XCTAssertEqual(spans(sql, .keyword), ["SELECT", "SELECT"])
    }

    func testCommentMarksAndKeywordsInsideAString() {
        let sql = "select '-- from 1 /*', $$ it's $$, \"from\" /* where\n1 */ from t"
        XCTAssertEqual(spans(sql, .string), ["'-- from 1 /*'", "$$ it's $$"])
        XCTAssertEqual(spans(sql, .comment), ["/* where\n1 */"])
        XCTAssertEqual(spans(sql, .keyword), ["select", "from"])
        XCTAssertEqual(spans(sql, .number), [])
    }

    func testTheBodyOfABlockIsColouredAsCode() {
        let sql = "DO $$\nBEGIN\n  DELETE FROM data WHERE id = '1a' AND n = 5; -- it's\nEND $$;"
        XCTAssertEqual(spans(sql, .string), ["$$", "'1a'", "$$"])
        XCTAssertEqual(spans(sql, .keyword), ["DO", "BEGIN", "DELETE", "FROM", "WHERE", "AND", "END"])
        XCTAssertEqual(spans(sql, .number), ["5"])
        XCTAssertEqual(spans(sql, .comment), ["-- it's"])
        // Only the lines on screen, cut off before the closing tag.
        XCTAssertEqual(spans(sql, .keyword, in: NSRange(location: 12, length: 15)), ["DELETE", "FROM"])
    }

    func testTheBodyOfAFunctionIsColouredAsCode() {
        let sql = "CREATE OR REPLACE FUNCTION f(a text DEFAULT $$if$$) RETURNS int LANGUAGE plpgsql AS $f$ "
            + "BEGIN EXECUTE $q$ select 1 $q$; RETURN 1; END $f$; SELECT language, $$ from $$"
        XCTAssertEqual(spans(sql, .string), ["$$if$$", "$f$", "$q$ select 1 $q$", "$f$", "$$ from $$"])
        XCTAssertEqual(spans(sql, .keyword), ["CREATE", "REPLACE", "FUNCTION", "DEFAULT", "RETURNS", "LANGUAGE",
                                              "AS", "BEGIN", "EXECUTE", "RETURN", "END", "SELECT"]
            .flatMap { $0 == "REPLACE" ? ["OR", $0] : [$0] })
    }

    func testABlockStillBeingWritten() {
        XCTAssertEqual(spans("DO $$ BEGIN SELECT 'a", .string), ["$$", "'a"])
        XCTAssertEqual(spans("DO $$", .string), ["$$"])
        XCTAssertEqual(spans("DO $$$", .string), ["$$"])
    }

    func testFollowsTheDialect() {
        XCTAssertEqual(spans(#"SELECT "a", 'b\'c' # note"#, .string, syntax: .mysql), [#""a""#, #"'b\'c'"#])
        XCTAssertEqual(spans("SELECT 1 # note", .comment, syntax: .mysql), ["# note"])
        XCTAssertEqual(spans("SELECT 1 # note", .comment), [])
    }

    func testARangeInsideAStringOpenedAboveIt() {
        let sql = "SELECT '\n" + String(repeating: "from x\n", count: 50) + "' FROM t"
        XCTAssertEqual(spans(sql, .keyword, in: NSRange(location: 100, length: 50)), [])
        XCTAssertEqual(spans(sql, .string, in: NSRange(location: 100, length: 50)).count, 1)
    }

    func testHugeTextStillColoursTheRange() {
        let sql = String(repeating: "SELECT 1;\n", count: 60_000)
        XCTAssertEqual(spans(sql, .keyword, in: NSRange(location: 550_000, length: 20)), ["SELECT", "SELECT"])
    }

    func testEmptyAndOutOfBounds() {
        XCTAssertEqual(spans("", .keyword), [])
        XCTAssertEqual(spans("SELECT", .keyword, in: NSRange(location: 50, length: 10)), [])
    }
}
