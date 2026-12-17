import XCTest
@testable import DBKit

final class ComparedConnectionTests: XCTestCase {
    private func side(_ name: String, _ path: [String], host: String = "db", port: Int = 5432, database: String = "shop") -> ComparedConnection {
        ComparedConnection(id: UUID(), name: name, path: path, host: host, port: port, database: database)
    }

    private func titles(_ a: ComparedConnection, _ b: ComparedConnection) -> [String] {
        let titles = ComparedSides.titles(a, b)
        return [titles.first, titles.second]
    }

    func testASideGoesByItsWholePath() {
        XCTAssertEqual(titles(side("shop", ["Client", "Production"]), side("shop", ["Client", "Dev"])),
                       ["Client / Production / shop", "Client / Dev / shop"])
        XCTAssertEqual(titles(side("shop", []), side("shop", ["Staging"])), ["shop", "Staging / shop"])
        XCTAssertFalse(ComparedSides.titles(side("s", ["A"]), side("s", ["B"])).isNameShared)
    }

    func testTheServerTellsNamesakesApart() {
        let eu = side("shop", ["Production"], host: "eu"), us = side("shop", ["Production"], host: "us")
        XCTAssertTrue(ComparedSides.titles(eu, us).isNameShared)
        XCTAssertEqual(titles(eu, us), ["Production / shop (eu)", "Production / shop (us)"])
        XCTAssertEqual(titles(side("s", [], port: 1), side("s", [], port: 2)), ["s (db:1)", "s (db:2)"])
        XCTAssertEqual(titles(side("s", [], database: "a"), side("s", [], database: "b")), ["s (a)", "s (b)"])
        XCTAssertEqual(titles(side("s", []), side("s", [])), ["s", "s"])
    }
}
