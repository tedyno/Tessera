import XCTest
@testable import DBKit

final class ConnectionFilterTests: XCTestCase {
    private let entries = [
        ("Shop Prod", ["Client", "Production"]), ("Collector Prod", ["Client", "Production"]),
        ("Shop Staging", ["Client", "Staging"]), ("Collector Staging", ["Client", "Staging"]),
        ("Shop Dev", ["Client", "Vývoj"]), ("Shop Dev Metrics", ["Client", "Vývoj"]),
        ("Collector Dev", ["Client", "Vývoj"]), ("Notes", []),
    ].map { ConnectionPlace.Entry(id: UUID(), name: $0.0, path: $0.1) }

    private func names(_ query: String, near path: [String] = ["Client", "Vývoj"]) -> [String] {
        ConnectionFilter.matches(entries, query: query, near: path).map(\.name)
    }

    func testListsOnlyWhatMatchesClosestFirst() {
        XCTAssertEqual(names("collector "), ["Collector Dev", "Collector Prod", "Collector Staging"])
        XCTAssertEqual(names("nothing"), [])
    }

    func testEveryWordCountsInAnyOrder() {
        XCTAssertEqual(names("collector staging"), ["Collector Staging"])
        XCTAssertEqual(names("production shop"), ["Shop Prod"])
        XCTAssertEqual(names("shop  met"), ["Shop Dev Metrics"])
    }

    func testIgnoresCaseAndAccents() {
        XCTAssertEqual(names("VYVOJ coll"), ["Collector Dev"])
    }

    func testNothingTypedListsAll() {
        XCTAssertEqual(names("  ").first, "Collector Dev")
        XCTAssertEqual(names("").count, entries.count)
        XCTAssertEqual(names("").last, "Notes")
    }

    func testAWordDoesNotMatchAcrossNames() {
        XCTAssertEqual(names("stagingshop"), [])
    }

    func testNamesakesKeepOneOrder() {
        let shops = [["B"], ["A"]].map { ConnectionPlace.Entry(id: UUID(), name: "shop", path: $0) }
        for order in [shops, shops.reversed()] {
            XCTAssertEqual(ConnectionFilter.matches(order, query: "shop", near: []).map(\.path), [["A"], ["B"]])
        }
    }
}
