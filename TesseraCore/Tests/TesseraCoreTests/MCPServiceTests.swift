import XCTest
@testable import DBKit

/// Records what the service asked for, so tests can assert which path ran.
private actor FakeSource: MCPDataSource {
    var connections: [MCPConnectionInfo]
    private(set) var readQueries: [String] = []
    private(set) var writeQueries: [String] = []
    var approveWrites = true

    init(connections: [MCPConnectionInfo]) { self.connections = connections }

    func listConnections() async -> [MCPConnectionInfo] { connections }
    func connection(named name: String) async -> MCPConnectionInfo? {
        connections.first { $0.name == name }
    }
    func serverInfo(connection: String) async throws -> [String: String] { ["version": "16.2"] }
    func listSchemas(connection: String) async throws -> [String] { ["public"] }
    func listTables(connection: String, schema: String?) async throws -> [MCPTableInfo] {
        [MCPTableInfo(schema: "public", name: "customers", kind: "table")]
    }
    func describeTable(connection: String, schema: String?, table: String) async throws -> MCPTableDetail {
        MCPTableDetail(schema: "public", table: table, columns: [], indexes: [])
    }
    func search(term: String) async -> MCPSearchResult {
        MCPSearchResult(hits: [], searched: ["shop"], skipped: [])
    }

    func runReadQuery(connection: String, sql: String, limit: Int?) async throws -> MCPQueryResult {
        readQueries.append(sql)
        return MCPQueryResult(columns: ["id"], textRows: [["1"]], truncated: false)
    }
    func runWriteQuery(connection: String, sql: String) async throws -> MCPQueryResult {
        writeQueries.append(sql)
        guard approveWrites else { throw MCPToolError("The user declined the write.") }
        return MCPQueryResult(columns: [], textRows: [], truncated: false, rowsAffected: 1)
    }

    private(set) var resultExports: [(sql: String, format: String)] = []
    func exportResult(connection: String, sql: String, format: String,
                      limit: Int?) async throws -> MCPExportResult {
        resultExports.append((sql, format))
        guard approveWrites else { throw MCPToolError("The user declined the export.") }
        return MCPExportResult(path: "/tmp/result.\(format)", bytes: 7)
    }

    private(set) var comparisons: [String] = []
    func compareSchemas(source: String, target: String, objects: [String], ignoringNames: Bool,
                        includingScript: Bool) async throws -> MCPSchemaComparison {
        comparisons.append("\(source) \(target) \(objects) \(ignoringNames) \(includingScript)")
        let empty = SchemaDescription(engine: .postgres)
        return MCPSchemaComparison(SchemaComparison(source: empty, target: empty), selection: nil,
                                   sourceName: source, targetName: target, script: nil)
    }

    private(set) var exports: [String] = []
    private(set) var imports: [String] = []

    func exportDump(connection: String, schemas: [String], tables: [String],
                    structure: Bool, data: Bool, gzip: Bool) async throws -> MCPExportResult {
        exports.append(connection)
        guard approveWrites else { throw MCPToolError("The user declined the export.") }
        return MCPExportResult(path: "/tmp/shop.sql", bytes: 42)
    }

    func importDump(connection: String, filePath: String) async throws -> MCPImportResult {
        imports.append(filePath)
        guard approveWrites else { throw MCPToolError("The user declined the import.") }
        return MCPImportResult(file: filePath, message: "ok")
    }
}

final class MCPServiceTests: XCTestCase {

    private let writable = MCPConnectionInfo(name: "staging", engine: "postgres",
                                             database: "shop", canWrite: true, isConnected: true)
    /// Exposed for reading only — MCP write permission withheld.
    private let readOnly = MCPConnectionInfo(name: "prod", engine: "postgres",
                                             database: "shop", canWrite: false, isConnected: true)

    private func call(_ service: MCPService, tool: String, _ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                   "params": ["name": tool, "arguments": arguments]]
        let data = try JSONSerialization.data(withJSONObject: body)
        let handled = await service.handle(data)
        let responseData = try XCTUnwrap(handled)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let content = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (try XCTUnwrap(content.first?["text"] as? String),
                result["isError"] as? Bool ?? false)
    }

    func testComparesOnlyTwoExposedConnectionsOfOneEngine() async throws {
        let source = FakeSource(connections: [writable, readOnly, MCPConnectionInfo(
            name: "legacy", engine: "mysql", database: "shop", canWrite: false, isConnected: true)])
        let service = MCPService(source: source)
        for (left, right) in [("staging", "hidden"), ("hidden", "staging"), ("staging", "staging"), ("staging", "legacy")] {
            let refused = try await call(service, tool: "compare_schemas", ["source": left, "target": right])
            XCTAssertTrue(refused.isError, "\(left) \(right)")
        }
        let missing = try await call(service, tool: "compare_schemas", ["source": "staging"])
        XCTAssertTrue(missing.isError)
        var comparisons = await source.comparisons
        XCTAssertEqual(comparisons, [])

        // Reading is all it takes, so neither side has to allow writing.
        let plain = try await call(service, tool: "compare_schemas", ["source": "prod", "target": "staging"])
        XCTAssertFalse(plain.isError)
        _ = try await call(service, tool: "compare_schemas", [
            "source": "staging", "target": "prod", "objects": ["orders"], "ignore_names": true, "script": true])
        comparisons = await source.comparisons
        XCTAssertEqual(comparisons, ["prod staging [] false false", "staging prod [\"orders\"] true true"])
        let writes = await source.writeQueries
        XCTAssertEqual(writes, [])
    }

    func testInitializeAdvertisesTools() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize"])
        let handled = await service.handle(data)
        let response = try XCTUnwrap(handled)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, MCPService.protocolVersion)
        XCTAssertNotNil((result["capabilities"] as? [String: Any])?["tools"])
    }

    /// The spec asks a server to answer with the revision the client requested when
    /// it can serve it — bumping ours must not push an older client off a version it
    /// already speaks.
    func testInitializeEchoesARevisionWeSupport() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        for asked in MCPService.supportedProtocolVersions {
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": asked]])
            let handled = await service.handle(data)
            let response = try XCTUnwrap(handled)
            let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
            let result = try XCTUnwrap(json["result"] as? [String: Any])
            XCTAssertEqual(result["protocolVersion"] as? String, asked)
        }
    }

    func testInitializeFallsBackToOurNewestForAnUnknownRevision() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": "1999-01-01"]])
        let handled = await service.handle(data)
        let response = try XCTUnwrap(handled)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        XCTAssertEqual(result["protocolVersion"] as? String, MCPService.protocolVersion)
    }

    func testNotificationsGetNoReply() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "method": "notifications/initialized"])
        let response = await service.handle(data)
        XCTAssertNil(response)
    }

    func testToolsListIncludesRunQuery() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        let handled = await service.handle(data)
        let response = try XCTUnwrap(handled)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        XCTAssertTrue(tools.contains { $0["name"] as? String == "run_query" })
        XCTAssertTrue(tools.contains { $0["name"] as? String == "describe_table" })
    }

    func testReadQueryRunsDirectly() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "run_query",
                                             ["connection": "staging", "sql": "SELECT 1"])
        XCTAssertFalse(isError)
        XCTAssertTrue(text.contains("\"rowCount\""))
        let reads = await source.readQueries
        let writes = await source.writeQueries
        XCTAssertEqual(reads, ["SELECT 1"])
        XCTAssertTrue(writes.isEmpty)
    }

    func testWriteGoesThroughApprovalPath() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        _ = try await call(service, tool: "run_query",
                           ["connection": "staging", "sql": "DELETE FROM t WHERE id = 1"])
        let reads = await source.readQueries
        let writes = await source.writeQueries
        XCTAssertTrue(reads.isEmpty)
        XCTAssertEqual(writes.count, 1)      // routed to the approving path, not run directly
    }

    func testWriteRefusedOnReadOnlyConnection() async throws {
        let source = FakeSource(connections: [readOnly])
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "run_query",
                                             ["connection": "prod", "sql": "DELETE FROM t"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("not permitted to write"))
        let writes = await source.writeQueries
        XCTAssertTrue(writes.isEmpty)        // never even offered for approval
    }

    func testUnknownConnectionIsRefused() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let (text, isError) = try await call(service, tool: "run_query",
                                             ["connection": "secret", "sql": "SELECT 1"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("Unknown connection"))
    }

    func testMultipleStatementsRefused() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let (text, isError) = try await call(service, tool: "run_query",
                                             ["connection": "staging", "sql": "SELECT 1; DROP TABLE t"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("single statement"))
    }

    func testSampleTableIsAlwaysRead() async throws {
        let source = FakeSource(connections: [readOnly])   // works even on read-only
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "sample_table",
                                          ["connection": "prod", "table": "customers", "limit": 5])
        XCTAssertFalse(isError)
        let reads = await source.readQueries
        XCTAssertEqual(reads.first, "SELECT * FROM \"customers\" LIMIT 5")
    }

    func testExplainRejectsWritingStatements() async throws {
        let service = MCPService(source: FakeSource(connections: [writable]))
        let (_, isError) = try await call(service, tool: "explain_query",
                                          ["connection": "staging", "sql": "DELETE FROM t"])
        XCTAssertTrue(isError)
    }

    // MARK: export_result

    /// Exporting must not become a back door for writes that run_query would gate.
    func testExportResultRejectsWritingStatements() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "export_result",
                                          ["connection": "staging", "sql": "DELETE FROM t"])
        XCTAssertTrue(isError)
        let exports = await source.resultExports
        XCTAssertTrue(exports.isEmpty)
    }

    func testExportDiagramRejectsUnknownStyleOptions() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (_, badEdge) = try await call(service, tool: "export_diagram",
                                          ["connection": "staging", "schema": "public",
                                           "edge_style": "zigzag"])
        XCTAssertTrue(badEdge)
        let (_, badBackground) = try await call(service, tool: "export_diagram",
                                                ["connection": "staging", "schema": "public",
                                                 "background": "stripes"])
        XCTAssertTrue(badBackground)
    }

    func testExportDiagramDefaultsToUnavailable() async throws {
        // FakeSource relies on the protocol's default implementation — a headless
        // data source has no diagram views to render with.
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "export_diagram",
                                             ["connection": "staging", "schema": "public"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("not available"))
    }

    func testExportResultRejectsUnknownFormat() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "export_result",
                                          ["connection": "staging", "sql": "SELECT 1",
                                           "format": "pdf"])
        XCTAssertTrue(isError)
        let exports = await source.resultExports
        XCTAssertTrue(exports.isEmpty)
    }

    func testExportResultDefaultsToCSV() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "export_result",
                                          ["connection": "staging", "sql": "SELECT 1"])
        XCTAssertFalse(isError)
        let exports = await source.resultExports
        XCTAssertEqual(exports.count, 1)
        XCTAssertEqual(exports.first?.format, "csv")
    }

    func testCreateTableGoesThroughApproval() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        _ = try await call(service, tool: "run_query",
                           ["connection": "staging", "sql": "CREATE TABLE t (a int)"])
        let writes = await source.writeQueries
        XCTAssertEqual(writes.count, 1)
    }

    func testExportGoesThroughApprovalPath() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "export_dump", ["connection": "staging"])
        XCTAssertFalse(isError)
        XCTAssertTrue(text.contains("shop.sql"), "unexpected payload: \(text)")
        let exports = await source.exports
        XCTAssertEqual(exports, ["staging"])
    }

    func testExportAllowedOnReadOnlyConnection() async throws {
        // Exporting only reads from the database, so read-only doesn't block it.
        let source = FakeSource(connections: [readOnly])
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "export_dump", ["connection": "prod"])
        XCTAssertFalse(isError)
    }

    func testImportRefusedOnReadOnlyConnection() async throws {
        let source = FakeSource(connections: [readOnly])
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "import_dump",
                                             ["connection": "prod", "file": "/tmp/a.sql"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("not permitted to write"))
        let imports = await source.imports
        XCTAssertTrue(imports.isEmpty)   // never even offered for approval
    }

    func testImportGoesThroughApprovalPath() async throws {
        let source = FakeSource(connections: [writable])
        let service = MCPService(source: source)
        let (_, isError) = try await call(service, tool: "import_dump",
                                          ["connection": "staging", "file": "/tmp/a.sql"])
        XCTAssertFalse(isError)
        let imports = await source.imports
        XCTAssertEqual(imports, ["/tmp/a.sql"])
    }

    func testDeclinedImportSurfacesAsError() async throws {
        let source = FakeSource(connections: [writable])
        await source.setApproveWrites(false)
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "import_dump",
                                             ["connection": "staging", "file": "/tmp/a.sql"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("declined"))
    }

    func testLimitMustBePositive() async throws {
        let source = FakeSource(connections: [MCPConnectionInfo(name: "shop", engine: "postgres", database: "shop",
                                                                canWrite: false, isConnected: true)])
        for limit in ["-5", "0", "1e300"] {
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"run_query","#
                + #""arguments":{"connection":"shop","sql":"SELECT 1","limit":\#(limit)}}}"#
            let reply = await MCPService(source: source).handle(Data(request.utf8))
            XCTAssertTrue(String(decoding: try XCTUnwrap(reply), as: UTF8.self).contains("above zero"), limit)
        }
        let queries = await source.readQueries
        XCTAssertEqual(queries, [])
    }

    func testBatchAndMalformedRequests() async throws {
        let service = MCPService(source: FakeSource(connections: []))
        let batch = #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","method":"notifications/initialized"},"#
            + #"{"jsonrpc":"2.0","id":"b","method":"ping"}]"#
        let reply = await service.handle(Data(batch.utf8))
        let answers = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(reply)) as? [[String: Any]])
        XCTAssertEqual(answers.count, 2)

        let broken = await service.handle(Data("nonsense".utf8))
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(broken)) as? [String: Any])
        XCTAssertTrue(answer["id"] is NSNull, "the id is required, null when unknown")
    }

    func testDeclinedWriteSurfacesAsError() async throws {
        let source = FakeSource(connections: [writable])
        await source.setApproveWrites(false)
        let service = MCPService(source: source)
        let (text, isError) = try await call(service, tool: "run_query",
                                             ["connection": "staging", "sql": "UPDATE t SET a = 1"])
        XCTAssertTrue(isError)
        XCTAssertTrue(text.contains("declined"))
    }
}

private extension FakeSource {
    func setApproveWrites(_ value: Bool) { approveWrites = value }
}

final class MCPConnectionNamesTests: XCTestCase {
    private func entry(_ name: String, _ path: [String], _ database: String = "shop") -> MCPConnectionNames.Entry {
        .init(id: UUID(), name: name, path: path, database: database)
    }

    func testEveryConnectionKeepsANameOfItsOwn() {
        let entries = [
            entry("prod", ["Acme", "DB"]), entry("prod", ["Beta", "DB"]),   // same folder name
            entry("prod", ["Beta", "Old"]), entry("local", []),
            entry("prod (Old)", ["X"]),                                     // named like a label
            entry("twin", ["T"]), entry("twin", ["T"]),                     // nothing tells them apart
        ]
        let names = MCPConnectionNames.unique(entries)
        XCTAssertEqual(Set(names.values), Set(entries.map(\.id)))
        XCTAssertEqual(names["local"], entries[3].id)
        XCTAssertEqual(names["prod (Acme / DB / shop)"], entries[0].id)
        XCTAssertEqual(names["prod (Beta / DB / shop)"], entries[1].id)
        XCTAssertNil(names["prod"])
    }
}

final class MCPJSONTests: XCTestCase {
    func testNumbersThatDoNotFitAreNotIntegers() {
        XCTAssertNil(JSONValue.number(1e300).intValue)
        XCTAssertNil(JSONValue.number(-.infinity).intValue)
        XCTAssertEqual(JSONValue.number(20.9).intValue, 20)
    }
}
