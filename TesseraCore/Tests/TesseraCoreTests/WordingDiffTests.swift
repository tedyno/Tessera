import XCTest
import DBKit

final class WordingDiffTests: XCTestCase {
    private func marks(_ source: String, _ target: String) -> (source: [String], target: [String]) {
        let diff = WordingDiff(source: source, target: target)
        return (diff.source.map { String(source[$0]) }, diff.target.map { String(target[$0]) })
    }

    func testMarksOnlyTheWordsThatDiffer() {
        let marks = marks("numeric(12,2) NOT NULL DEFAULT 0", "numeric(10,2) DEFAULT 0")
        XCTAssertEqual(marks.source, ["12", "NOT NULL"])
        XCTAssertEqual(marks.target, ["10"])
    }

    func testOneSideCanHaveMore() {
        let marks = marks("FOREIGN KEY (a) REFERENCES t(id) ON DELETE CASCADE", "FOREIGN KEY (a) REFERENCES t(id)")
        XCTAssertEqual(marks.source, ["ON DELETE CASCADE"])
        XCTAssertEqual(marks.target, [])
    }

    func testEqualAndUnrelatedTextsHaveNoMarks() {
        XCTAssertEqual(WordingDiff(source: "text", target: "text"), WordingDiff(source: "", target: ""))
        XCTAssertEqual(marks("orders_by_customer", "idx").source, [])
        XCTAssertEqual(marks("", "text").target, [])
    }

    func testSpacesAloneAreNotMarked() {
        let marks = marks("SELECT a,b", "SELECT a, b")
        XCTAssertEqual(marks.source, [])
        XCTAssertEqual(marks.target, [])
    }

    func testCharactersOutsideTheBasicPlane() {
        let marks = marks("DEFAULT '🎉 nový' x", "DEFAULT '🎉 starý' x")
        XCTAssertEqual(marks.source, ["nový"])
        XCTAssertEqual(marks.target, ["starý"])
    }

    func testVeryLongDefinitionsAreMarkedAsAWhole() {
        let start = ContinuousClock.now
        let source = "SELECT " + (0..<60_000).map { "a\($0)" }.joined(separator: ",") + " FROM t"
        let target = "SELECT " + (0..<60_000).map { "b\($0)" }.joined(separator: ",") + " FROM t"
        let diff = WordingDiff(source: source, target: target)
        XCTAssertEqual(diff.source.count, 1)
        XCTAssertEqual(diff.target.count, 1)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }
}
