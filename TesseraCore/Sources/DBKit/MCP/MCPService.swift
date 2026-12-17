import Foundation

/// The MCP server's protocol layer: turns JSON-RPC requests into calls on an
/// `MCPDataSource`. Transport-agnostic and pure, so the policy below is testable.
///
/// Access rules enforced here (the app enforces them again — defence in depth):
/// * only connections the app exposes are visible at all,
/// * a single statement per call,
/// * reads run directly; writes need approval and are refused on read-only
///   connections.
public struct MCPService: Sendable {
    /// Newest MCP revision we speak. Tool annotations arrived in `2025-03-26`, so a
    /// client pinned below that simply won't see them — the tools still work.
    public static let protocolVersion = "2025-06-18"

    /// Revisions we can serve, newest first. A client asking for one of these gets it
    /// back verbatim, per the spec; anything else is answered with our newest and the
    /// client decides whether it can live with that.
    public static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    public static let serverName = "tessera"

    private let source: any MCPDataSource
    private let serverVersion: String

    public init(source: any MCPDataSource, serverVersion: String = "1.0.0") {
        self.source = source
        self.serverVersion = serverVersion
    }

    /// Handles one JSON-RPC message. Returns nil for notifications (no reply).
    public func handle(_ data: Data) async -> Data? {
        let decoder = JSONDecoder()
        if let request = try? decoder.decode(JSONRPCRequest.self, from: data) {
            return await respond(to: request).map(encode)
        }
        // Revision 2025-03-26 lets a client send several messages at once.
        if let batch = try? decoder.decode([JSONRPCRequest].self, from: data), !batch.isEmpty {
            var responses: [JSONRPCResponse] = []
            for request in batch {
                if let response = await respond(to: request) { responses.append(response) }
            }
            return responses.isEmpty ? nil : encode(responses)
        }
        return encode(JSONRPCResponse(id: nil, error: .invalidRequest("Malformed JSON-RPC request.")))
    }

    private func respond(to request: JSONRPCRequest) async -> JSONRPCResponse? {
        if request.isNotification {
            return nil   // e.g. "notifications/initialized"
        }
        let response: JSONRPCResponse
        switch request.method {
        case "initialize":
            // Remember who connected (Claude Code, Codex, an editor…) so approval
            // prompts can name the actual client instead of guessing.
            if let info = request.params?.objectValue?["clientInfo"]?.objectValue,
               let name = info["name"]?.stringValue, !name.isEmpty {
                await source.clientIdentified(name: name, version: info["version"]?.stringValue)
            }
            let asked = request.params?.objectValue?["protocolVersion"]?.stringValue
            response = JSONRPCResponse(id: request.id, result: initializeResult(asked))
        case "ping":
            response = JSONRPCResponse(id: request.id, result: .object([:]))
        case "tools/list":
            response = JSONRPCResponse(id: request.id, result: .object(["tools": MCPTools.catalog]))
        case "tools/call":
            response = await callTool(request)
        default:
            response = JSONRPCResponse(id: request.id, error: .methodNotFound(request.method))
        }
        return response
    }

    private func initializeResult(_ requested: String?) -> JSONValue {
        let version = Self.supportedProtocolVersions.contains(requested ?? "")
            ? (requested ?? Self.protocolVersion) : Self.protocolVersion
        return .object([
            "protocolVersion": .string(version),
            "capabilities": .object(["tools": .object([:])]),
            "serverInfo": .object([
                "name": .string(Self.serverName),
                "version": .string(serverVersion),
            ]),
        ])
    }

    // MARK: Tool dispatch

    private func callTool(_ request: JSONRPCRequest) async -> JSONRPCResponse {
        guard let params = request.params?.objectValue,
              let name = params["name"]?.stringValue else {
            return JSONRPCResponse(id: request.id, error: .invalidParams("Missing tool name."))
        }
        let arguments = params["arguments"]?.objectValue ?? [:]
        do {
            let payload = try await run(tool: name, arguments: arguments)
            return JSONRPCResponse(id: request.id, result: toolContent(payload, isError: false))
        } catch let error as MCPToolError {
            // Tool-level failures come back as content, per MCP, so the model can react.
            return JSONRPCResponse(id: request.id, result: toolContent(.string(error.message), isError: true))
        } catch let error as MCPSQLPolicy.Rejection {
            return JSONRPCResponse(id: request.id, result: toolContent(.string(error.reason), isError: true))
        } catch {
            return JSONRPCResponse(id: request.id, result: toolContent(.string(String(describing: error)),
                                                                       isError: true))
        }
    }

    private func run(tool: String, arguments: [String: JSONValue]) async throws -> JSONValue {
        switch tool {
        case "list_connections":
            return try encodeJSON(await source.listConnections())

        case "server_info":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            return try encodeJSON(await source.serverInfo(connection: connection))

        case "list_schemas":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            return try encodeJSON(await source.listSchemas(connection: connection))

        case "list_tables":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            return try encodeJSON(await source.listTables(connection: connection,
                                                          schema: arguments["schema"]?.stringValue))

        case "describe_table":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            let table = try string(arguments, "table")
            return try encodeJSON(await source.describeTable(connection: connection,
                                                             schema: arguments["schema"]?.stringValue,
                                                             table: table))

        case "search":
            return try encodeJSON(await source.search(term: try string(arguments, "term")))

        case "compare_schemas":
            let names = (source: try string(arguments, "source"), target: try string(arguments, "target"))
            let engines = (try engine(of: try await requireConnection(names.source)),
                           try engine(of: try await requireConnection(names.target)))
            guard names.source != names.target else {
                throw MCPToolError("“source” and “target” are the same connection.")
            }
            guard engines.0.isComparable(with: engines.1) else {
                throw MCPToolError("\(engines.0.displayName) can't be compared with \(engines.1.displayName).")
            }
            return try encodeJSON(await source.compareSchemas(
                source: names.source, target: names.target, objects: stringList(arguments, "objects"),
                ignoringNames: arguments["ignore_names"].flatMap(boolValue) ?? false,
                includingScript: arguments["script"].flatMap(boolValue) ?? false))

        case "sample_table":
            let connection = try string(arguments, "connection")
            let info = try await requireConnection(connection)
            let table = try string(arguments, "table")
            let schema = arguments["schema"]?.stringValue
            let limit = try limit(arguments) ?? 20
            let engine = try engine(of: info)
            guard !engine.isKeyValue else {
                throw MCPToolError("Redis has no tables to sample — read keys with run_query (e.g. SCAN 0, GET key).")
            }
            let target = SchemaDDL.qualified(schema: schema, table: table, for: engine)
            let sql = "SELECT * FROM \(target) LIMIT \(limit)"
            return try encodeJSON(await source.runReadQuery(connection: connection, sql: sql, limit: limit))

        case "explain_query":
            let connection = try string(arguments, "connection")
            let info = try await requireConnection(connection)
            let sql = try string(arguments, "sql")
            let engine = try engine(of: info)
            guard engine.consolePipeline.supportsExplain else {
                throw MCPToolError("\(engine.displayName) has no query plans.")
            }
            // Guard the inner statement, then explain it — EXPLAIN alone never writes.
            let (statement, access) = try MCPSQLPolicy.classify(sql, engine: engine)
            guard access == .readOnly else {
                throw MCPToolError("Only read-only statements can be explained over MCP.")
            }
            // SHOW/DESCRIBE are read-only but cannot be EXPLAINed — building
            // "EXPLAIN SHOW …" would just produce a syntax error at the server.
            guard ["SELECT", "WITH", "TABLE", "VALUES"].contains(
                SQLText.leadingKeyword(statement, syntax: engine.dialect.syntax)) else {
                throw MCPToolError("Only SELECT-style statements can be explained.")
            }
            let prefix = engine.dialect.explainPrefix(analyze: false).prefix
            return try encodeJSON(await source.runReadQuery(connection: connection,
                                                            sql: prefix + statement, limit: nil))

        case "run_query":
            return try await runQuery(arguments)

        case "export_result":
            let connection = try string(arguments, "connection")
            let info = try await requireConnection(connection)
            let sql = try string(arguments, "sql")
            // Exporting must never be a way to smuggle a write past the approval that
            // run_query would demand, so only read-only statements are accepted.
            let (statement, access) = try MCPSQLPolicy.classify(sql, engine: engine(of: info))
            guard access == .readOnly else {
                throw MCPToolError("Only read-only statements can be exported.")
            }
            let format = arguments["format"]?.stringValue ?? "csv"
            guard ResultExport.Format(rawValue: format.lowercased()) != nil else {
                throw MCPToolError("Unknown format “\(format)”. Use csv, xlsx, json or sql.")
            }
            return try encodeJSON(await source.exportResult(
                connection: connection, sql: statement, format: format.lowercased(),
                limit: try limit(arguments)))

        case "export_diagram":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            let edgeStyle = arguments["edge_style"]?.stringValue ?? "curved"
            guard ["curved", "orthogonal"].contains(edgeStyle) else {
                throw MCPToolError("Unknown edge_style “\(edgeStyle)”. Use curved or orthogonal.")
            }
            let background = arguments["background"]?.stringValue ?? "plain"
            guard ["plain", "dots", "grid"].contains(background) else {
                throw MCPToolError("Unknown background “\(background)”. Use plain, dots or grid.")
            }
            return try encodeJSON(await source.exportDiagram(
                connection: connection,
                schema: try string(arguments, "schema"),
                table: arguments["table"]?.stringValue,
                keysOnly: arguments["keys_only"].flatMap(boolValue) ?? false,
                onlyConnected: arguments["only_connected"].flatMap(boolValue),
                edgeStyle: edgeStyle, background: background))

        case "export_dump":
            let connection = try string(arguments, "connection")
            try await requireConnection(connection)
            // Reading data out is safe for the database, but it writes a file, so the
            // app still asks. The destination is chosen by the app, not by MCP.
            return try encodeJSON(await source.exportDump(
                connection: connection,
                schemas: stringList(arguments, "schemas"),
                tables: stringList(arguments, "tables"),
                structure: arguments["structure"].flatMap(boolValue) ?? true,
                data: arguments["data"].flatMap(boolValue) ?? true,
                gzip: arguments["gzip"].flatMap(boolValue) ?? false))

        case "import_dump":
            let connection = try string(arguments, "connection")
            let info = try await requireConnection(connection)
            guard info.canWrite else {
                throw MCPToolError("“\(connection)” is not permitted to write over MCP, "
                                   + "so importing is refused.")
            }
            return try encodeJSON(await source.importDump(connection: connection,
                                                          filePath: try string(arguments, "file")))

        // MARK: Connection management
        //
        // No approval and no `requireConnection`: these manage the organizer itself
        // and deliberately see connections that aren't exposed for querying.

        case "list_organizer":
            return try encodeJSON(await source.organizer())

        case "create_connection":
            let spec = MCPConnectionSpec(
                name: try string(arguments, "name"),
                engine: try string(arguments, "engine"),
                // host/user are validated per engine by MCPConnectionPolicy —
                // file-based engines legitimately have neither.
                host: arguments["host"]?.stringValue ?? "",
                port: arguments["port"]?.intValue,
                database: try string(arguments, "database"),
                user: arguments["user"]?.stringValue ?? "",
                password: arguments["password"]?.stringValue,
                tls: arguments["tls"]?.stringValue,
                parentID: arguments["parent_id"]?.stringValue,
                readOnly: arguments["read_only"]?.boolValue,
                sshAlias: arguments["ssh_alias"]?.stringValue,
                sshHost: arguments["ssh_host"]?.stringValue,
                sshPort: arguments["ssh_port"]?.intValue,
                sshUser: arguments["ssh_user"]?.stringValue,
                sshKeyPath: arguments["ssh_key_path"]?.stringValue)
            return try encodeJSON(await source.createConnection(spec))

        case "update_connection":
            let changes = MCPConnectionChanges(
                name: arguments["name"]?.stringValue,
                host: arguments["host"]?.stringValue,
                port: arguments["port"]?.intValue,
                database: arguments["database"]?.stringValue,
                user: arguments["user"]?.stringValue,
                tls: arguments["tls"]?.stringValue,
                readOnly: arguments["read_only"]?.boolValue,
                color: arguments["color"]?.stringValue)
            return try encodeJSON(await source.updateConnection(
                id: try string(arguments, "connection_id"), changes: changes))

        case "duplicate_connection":
            return try encodeJSON(await source.duplicateConnection(
                id: try string(arguments, "connection_id"),
                name: arguments["name"]?.stringValue))

        case "delete_connection":
            return try encodeJSON(await source.deleteConnection(
                id: try string(arguments, "connection_id")))

        case "restore_connection":
            return try encodeJSON(await source.restoreConnection(
                id: try string(arguments, "connection_id")))

        case "move_connection":
            return try encodeJSON(await source.moveConnection(
                id: try string(arguments, "connection_id"),
                parentID: try string(arguments, "parent_id"),
                index: arguments["index"]?.intValue))

        case "create_container":
            return try encodeJSON(await source.createContainer(
                name: try string(arguments, "name"),
                kind: try string(arguments, "kind"),
                parentID: arguments["parent_id"]?.stringValue))

        default:
            throw MCPToolError("Unknown tool: \(tool)")
        }
    }

    /// The security-critical path: classify, then read directly or route writes
    /// through approval — never on a read-only connection.
    private func runQuery(_ arguments: [String: JSONValue]) async throws -> JSONValue {
        let connection = try string(arguments, "connection")
        let info = try await requireConnection(connection)
        let sql = try string(arguments, "sql")
        let (statement, access) = try MCPSQLPolicy.classify(sql, engine: engine(of: info))

        switch access {
        case .readOnly:
            let limit = try limit(arguments)
            return try encodeJSON(await source.runReadQuery(connection: connection,
                                                            sql: statement, limit: limit))
        case .write:
            guard info.canWrite else {
                throw MCPToolError("“\(connection)” is not permitted to write over MCP "
                                   + "(enable it for this connection in Tessera; a read-only "
                                   + "connection can never be granted write access).")
            }
            return try encodeJSON(await source.runWriteQuery(connection: connection, sql: statement))
        }
    }

    // MARK: Helpers

    /// An engine this build doesn't know can't be classified safely, so it's refused.
    private func engine(of info: MCPConnectionInfo) throws -> DatabaseKind {
        guard let engine = DatabaseKind(rawValue: info.engine.lowercased()) else {
            throw MCPToolError("Unknown engine “\(info.engine)”.")
        }
        return engine
    }

    @discardableResult
    private func requireConnection(_ name: String) async throws -> MCPConnectionInfo {
        guard let info = await source.connection(named: name) else {
            throw MCPToolError("Unknown connection “\(name)”. It may not exist, or MCP access "
                               + "is not enabled for it in Tessera.")
        }
        return info
    }

    private func limit(_ arguments: [String: JSONValue]) throws -> Int? {
        guard let value = arguments["limit"], value != .null else { return nil }
        guard let limit = value.intValue, limit > 0 else {
            throw MCPToolError("“limit” must be a whole number above zero.")
        }
        return limit
    }

    private func stringList(_ arguments: [String: JSONValue], _ key: String) -> [String] {
        guard case .array(let values)? = arguments[key] else { return [] }
        return values.compactMap(\.stringValue)
    }

    private func boolValue(_ value: JSONValue) -> Bool? {
        if case .bool(let flag) = value { return flag }
        return nil
    }

    private func string(_ arguments: [String: JSONValue], _ key: String) throws -> String {
        guard let value = arguments[key]?.stringValue, !value.isEmpty else {
            throw MCPToolError("Missing required argument “\(key)”.")
        }
        return value
    }

    /// MCP tool results are a list of content blocks; JSON goes in a text block.
    private func toolContent(_ payload: JSONValue, isError: Bool) -> JSONValue {
        let text: String
        if case .string(let message) = payload {
            text = message
        } else {
            text = (try? JSONEncoder().encode(payload)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(isError),
        ])
    }

    /// Straight to the text a result is sent as: a detour through `JSONValue` would
    /// hold a large result three times over.
    private func encodeJSON<T: Encodable>(_ value: T) throws -> JSONValue {
        .string(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }

    private func encode<T: Encodable>(_ response: T) -> Data {
        (try? JSONEncoder().encode(response)) ?? Data("{}".utf8)
    }
}
