import XCTest
import DBKit

final class ConnectionPlaceTests: XCTestCase {
    private func labels(_ connections: [(name: String, path: [String])]) -> [ConnectionPlace] {
        let entries = connections.map { ConnectionPlace.Entry(id: UUID(), name: $0.name, path: $0.path) }
        let places = ConnectionPlace.places(of: entries)
        return entries.indices.map { index in places[idOf(entries, index)]! }
    }

    private func idOf(_ entries: [ConnectionPlace.Entry], _ index: Int) -> UUID { entries[index].id }

    func testTheDeepestFolderIsEnoughWhenItDiffers() {
        let places = labels([("shop", ["Client A", "Staging"]), ("shop", ["Client A", "Production"]), ("logs", ["Client A"])])
        XCTAssertEqual(places.map(\.label), ["Staging", "Production", "Client A"])
        XCTAssertEqual(places.map(\.isNameShared), [true, true, false])
    }

    func testTheSameFolderNameBringsInTheWorkspace() {
        let places = labels([("shop", ["Client A", "Production"]), ("shop", ["Client B", "Production"]),
                             ("shop", ["Client B", "Staging"])])
        XCTAssertEqual(places.map(\.label), ["Client A › Production", "Client B › Production", "Staging"])
    }

    func testFoldersInBetweenAppearOnlyWhenTheWorkspaceIsNotEnough() {
        XCTAssertEqual(labels([("shop", ["A", "EU", "Production"]), ("shop", ["B", "EU", "Production"]),
                               ("shop", ["Production"])]).map(\.label),
                       ["A › … › Production", "B › … › Production", "Production"])
        XCTAssertEqual(labels([("shop", ["A", "EU", "Production"]), ("shop", ["A", "US", "Production"])]).map(\.label),
                       ["A › EU › Production", "A › US › Production"])
    }

    func testLongNamesAreCutUnlessThatMakesThemEqual() {
        let first = "Client with a very long name 1 of the workspace", second = "Client with a very long name 2 of the workspace"
        let equal = labels([("shop", [first, "Production"]), ("shop", [second, "Production"])])
        XCTAssertEqual(equal.map(\.label), ["\(first) › Production", "\(second) › Production"])
        let distinct = labels([("shop", [first, "Production"]), ("shop", ["B", "Production"])])
        XCTAssertLessThanOrEqual(distinct[0].label.count, 32)
        XCTAssertTrue(distinct[0].label.hasSuffix("› Production"), distinct[0].label)
    }

    func testIdenticalPlacesEndRatherThanLoop() {
        XCTAssertEqual(labels([("shop", ["A"]), ("shop", ["A"]), ("x", [])]).map(\.label), ["A", "A", ""])
    }

    func testShorteningKeepsTheEnds() {
        XCTAssertEqual(ConnectionPlace.shortened(["A", "B"], limit: 20), "A › B")
        XCTAssertEqual(ConnectionPlace.shortened(["Client", "Europe and Africa", "Production"], limit: 24), "Client › … › Production")
        let long = ConnectionPlace.shortened(["An exceedingly long workspace", "Second", "An equally long folder name"], limit: 30)
        XCTAssertLessThanOrEqual(long.count, 30)
        XCTAssertTrue(long.hasPrefix("An e") && long.hasSuffix("name"), long)
        XCTAssertEqual(ConnectionPlace.shortened(["A client with a long name", "EU", "Production"], limit: 26),
                       "A cl…name › … › Production")
        XCTAssertEqual(ConnectionPlace.shortened(["Client", "A very long folder name"], limit: 20), "Client › A ver… name")
        XCTAssertEqual(ConnectionPlace.shortened([], limit: 5), "")
        XCTAssertEqual(ConnectionPlace.shortened(["abcdefghij"], limit: 5), "ab…ij")
    }
}
