import XCTest
@testable import DBKit

final class MCPSchemaComparisonTests: XCTestCase {
    private typealias Table = SchemaDescription.Table

    private func table(_ name: String, _ columns: String...) -> Table {
        Table(name: .init(schema: "public", name: name), columns: columns.map { .init(name: $0, type: "integer") })
    }

    private var comparison: SchemaComparison {
        SchemaComparison(
            source: SchemaDescription(engine: .postgres, serverVersion: "18.1", schemas: ["public"],
                                      tables: [table("orders", "id", "total"), table("coupon", "id"), table("same", "id")]),
            target: SchemaDescription(engine: .postgres, serverVersion: "17.2", schemas: ["public"],
                                      tables: [table("orders", "id"), table("old", "id"), table("same", "id")]))
    }

    private func result(_ names: [String] = [], script: String? = nil) throws -> MCPSchemaComparison {
        let comparison = comparison
        return MCPSchemaComparison(comparison, selection: try MCPSchemaComparison.selection(names, in: comparison),
                                   sourceName: "Staging", targetName: "Prod", script: script)
    }

    func testListsWhatDiffersAndHow() throws {
        let result = try result(script: "SELECT 1")
        XCTAssertEqual(result.objects.map { "\($0.kind) \($0.schema ?? "") \($0.name) \($0.change)" },
                       ["table public coupon onlyInSource", "table public old onlyInTarget", "table public orders different"])
        XCTAssertEqual(result.objects.map { $0.differences?.count }, [nil, nil, 1])
        XCTAssertEqual(result.objects.map(\.definition), [nil, nil, nil])
        let difference = try XCTUnwrap(result.objects[2].differences?.first)
        XCTAssertEqual([difference.kind, difference.name, difference.change], ["column", "total", "onlyInSource"])
        XCTAssertEqual(difference.source, "integer")
        XCTAssertNil(difference.target)
        XCTAssertEqual(result.identicalCount, 1)
        XCTAssertNotNil(result.note)
        XCTAssertEqual(result.script, "SELECT 1")
    }

    func testNamesLimitTheResultAndBringDefinitions() throws {
        let result = try result(["public.COUPON"])
        XCTAssertEqual(result.objects.map(\.name), ["coupon"])
        XCTAssertEqual(result.objects.first?.definition, ["id integer"])
        XCTAssertNil(result.identicalCount)
    }

    func testAnIdenticalObjectIsNotTheSameAsAnUnknownOne() throws {
        XCTAssertEqual(try result(["same"]).objects, [])
        XCTAssertThrowsError(try result(["orders", "ordres"])) {
            XCTAssertEqual($0 as? MCPToolError, MCPToolError("“ordres” is on neither side."))
        }
    }

    func testWhatIsMissingIsLeftOutOfTheJSON() throws {
        let json = String(decoding: try JSONEncoder().encode(try result(["orders"])), as: UTF8.self)
        for key in ["script", "definition", "identicalCount", "onlyRenamed"] { XCTAssertFalse(json.contains("\"\(key)\""), key) }
    }
}
