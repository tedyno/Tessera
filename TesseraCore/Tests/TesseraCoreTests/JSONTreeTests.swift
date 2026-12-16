import XCTest
@testable import DBKit

final class JSONTreeTests: XCTestCase {

    func testNonContainerReturnsNil() {
        XCTAssertNil(JSONTreeNode.parse("42"))
        XCTAssertNil(JSONTreeNode.parse("\"hello\""))
        XCTAssertNil(JSONTreeNode.parse("not json"))
        XCTAssertNil(JSONTreeNode.parse(""))
    }

    func testObjectKeysAreSortedAndTyped() {
        let node = JSONTreeNode.parse(#"{"b": 1, "a": "x", "c": true, "d": null}"#)
        XCTAssertEqual(node?.value, .object(count: 4))
        XCTAssertEqual(node?.children.map(\.key), ["a", "b", "c", "d"])
        XCTAssertEqual(node?.children.map(\.value),
                       [.string("x"), .number("1"), .bool(true), .null])
    }

    func testArrayChildrenAreIndexed() {
        let node = JSONTreeNode.parse(#"[10, "two", false]"#)
        XCTAssertEqual(node?.value, .array(count: 3))
        XCTAssertEqual(node?.children.map(\.key), ["[0]", "[1]", "[2]"])
        XCTAssertEqual(node?.children.map(\.value), [.number("10"), .string("two"), .bool(false)])
    }

    func testBooleanIsNotMistakenForNumber() {
        let node = JSONTreeNode.parse(#"{"flag": true}"#)
        XCTAssertEqual(node?.children.first?.value, .bool(true))
    }

    func testOverSizedInputIsRejected() {
        let big = "[" + Array(repeating: "1", count: 200_000).joined(separator: ",") + "]"
        XCTAssertNil(JSONTreeNode.parse(big))   // over the 256 KB cap
    }

    func testValuesAreShownAsStored() {
        let node = JSONTreeNode.parse(#"{"a": 1.10, "b": 12345678901234567890.123456789, "c": 1e400, "a": 2}"#)
        XCTAssertEqual(node?.value, .object(count: 4))
        XCTAssertEqual(node?.children.map(\.key), ["a", "a", "b", "c"])
        XCTAssertEqual(node?.children.map(\.value), [.number("1.10"), .number("2"),
                                                     .number("12345678901234567890.123456789"), .number("1e400")])
    }

    func testEscapes() {
        let node = JSONTreeNode.parse(#"["\"\\\/\b\f\n\r\t", "\u017e\ud83d\ude00", "\ud800x", {"k\u0031": null}]"#)
        XCTAssertEqual(node?.children.map(\.value), [.string("\"\\/\u{8}\u{c}\n\r\t"), .string("ž😀"),
                                                     .string("\u{FFFD}x"), .object(count: 1)])
        XCTAssertEqual(node?.children.last?.children.first?.key, "k1")
    }

    /// A tree that lists only some of the items would pass for the whole value.
    func testTooManyNodesMeansNoTree() {
        func list(_ count: Int) -> String { "[" + Array(repeating: "1", count: count).joined(separator: ",") + "]" }
        XCTAssertEqual(JSONTreeNode.parse(list(3_999))?.children.count, 3_999)
        XCTAssertNil(JSONTreeNode.parse(list(4_000)))
    }

    func testDeepNestingIsRefused() {
        XCTAssertNotNil(JSONTreeNode.parse(String(repeating: "[", count: 500) + String(repeating: "]", count: 500)))
        XCTAssertNil(JSONTreeNode.parse(String(repeating: "[", count: 100_000) + String(repeating: "]", count: 100_000)))
    }

    func testPrettyPrintingLargeValues() {
        let big = #"{"z": 1.10, "a": ["# + Array(repeating: "1.0", count: 100_000).joined(separator: ",") + "]}"
        XCTAssertNil(JSONText.prettyPrinted(big))
        XCTAssertTrue(JSONText.prettyPrinted(big, limit: JSONText.outputLimit)!.hasPrefix("{\n  \"z\": 1.10,"))
    }
}
