import Foundation
import DBKit
import PostgresNIO
import NIOPosix
import NIOSSL
import Logging

/// PostgreSQL implementation of `DatabaseDriver`, built on PostgresNIO.
///
/// The session's own driver browses through a connection pool. A pool hands every
/// query whichever connection is free, which is no place for a transaction, so a
/// console gets a `dedicatedSession`: the same driver on one connection of its own.
public actor PostgresDriver: DatabaseDriver {
    private struct Target: Sendable {
        var profile: ConnectionProfile
        var secrets: Secrets
        var endpoint: NetworkEndpoint
    }

    /// Set on a dedicated session: the driver it came from, whose pool carries the
    /// cancel requests the busy connection can't.
    private let owner: PostgresDriver?
    private let readOnly: Bool

    private var target: Target?
    private var client: PostgresClient?
    private var runTask: Task<Void, Never>?
    /// The one connection of a dedicated session.
    private var connection: PostgresConnection?
    private var state = SQLSessionState()
    private var serverSyntax = SQLSyntax.postgres

    /// Backend PIDs of queries running right now. A set, because a pooled driver can be
    /// mid-query several times over.
    private var runningBackendPIDs: Set<Int> = []
    /// PID per connection, so only the first query on one pays for the extra
    /// `pg_backend_pid()` round-trip.
    private var backendPIDCache: [PostgresConnection.ID: Int] = [:]
    private static let logger = Logger(label: "io.github.tedyno.tessera.postgres")
    /// Not the library's choice on a Mac, Network.framework, which waits for a server that
    /// refuses to change its mind and then reports a time-out.
    private static let network = MultiThreadedEventLoopGroup.singleton
    private static let connectionIDs = ConnectionIDs()

    // Serializes a dedicated session: a statement and what goes around it (a cursor, a
    // savepoint) must not interleave with another.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {
        owner = nil
        readOnly = false
    }

    private init(owner: PostgresDriver, readOnly: Bool) {
        self.owner = owner
        self.readOnly = readOnly
    }

    private final class ConnectionIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var last = 0
        func next() -> Int { lock.withLock { last += 1; return last } }
    }

    private func lock() async {
        while busy { await withCheckedContinuation { waiters.append($0) } }
        busy = true
    }

    private func unlock() {
        busy = false
        if !waiters.isEmpty { waiters.removeFirst().resume() }
    }

    // MARK: Connection

    public func connect(profile: ConnectionProfile, secrets: Secrets, endpoint: NetworkEndpoint) async throws {
        // Drop any prior connection so re-opening a driver is clean.
        await close()
        target = Target(profile: profile, secrets: secrets, endpoint: endpoint)
        do {
            let probe = try await openConnection()
            if owner == nil {
                // The pool retries a server that refuses for as long as it is asked to,
                // and never says why. A single connection does, at once.
                connection = nil
                try? await probe.close()
                guard target != nil else { throw CancellationError() }
                openPool()
            }
            // Fails fast on bad credentials, and tells how the server reads '\'.
            let setting = try await execute("SHOW standard_conforming_strings", maxRows: nil)
            if setting.rows.first?.first?.text == "off" { serverSyntax.backslashEscapes = true }
        } catch {
            await close()
            guard case DatabaseError.queryFailed(let message) = error else { throw error }
            throw DatabaseError.connectionFailed(message)
        }
    }

    public func dedicatedSession(readOnly: Bool) async throws -> any DatabaseDriver {
        guard let target else { throw DatabaseError.notConnected }
        let driver = PostgresDriver(owner: owner ?? self, readOnly: readOnly)
        try await driver.connect(profile: target.profile, secrets: target.secrets, endpoint: target.endpoint)
        return driver
    }

    private func openPool() {
        guard let target else { return }
        var configuration = PostgresClient.Configuration(
            host: target.endpoint.host,
            port: target.endpoint.port,
            username: target.profile.username,
            password: target.secrets.databasePassword,
            database: target.profile.database,
            tls: Self.makeTLS(target.profile.tlsMode)
        )
        configuration.options.tlsServerName = NetworkEndpoint.tlsServerName(for: target.profile.host)
        let client = PostgresClient(configuration: configuration, eventLoopGroup: Self.network)
        self.client = client
        // The pool only works while `run()` is executing; keep it alive in a task.
        runTask = Task { await client.run() }
    }

    private func openConnection() async throws -> PostgresConnection {
        guard let target else { throw DatabaseError.notConnected }
        do {
            var configuration = PostgresConnection.Configuration(
                host: target.endpoint.host,
                port: target.endpoint.port,
                username: target.profile.username,
                password: target.secrets.databasePassword,
                database: target.profile.database,
                tls: try Self.makeConnectionTLS(target.profile.tlsMode)
            )
            configuration.options.tlsServerName = NetworkEndpoint.tlsServerName(for: target.profile.host)
            let connection = try await PostgresConnection.connect(
                on: Self.network.next(), configuration: configuration, id: Self.connectionIDs.next(), logger: Self.logger)
            self.connection = connection
            state = SQLSessionState()
            backendPIDCache = [:]
            return connection
        } catch {
            throw DatabaseError.connectionFailed(Self.queryErrorMessage(error))
        }
    }

    /// The dedicated connection, replacing one the server dropped — but not silently
    /// when something of the user's went down with it.
    private func liveConnection() async throws -> PostgresConnection {
        guard target != nil else { throw DatabaseError.notConnected }
        if let connection, !connection.isClosed { return connection }
        let lostState = connection != nil && !state.isDisposable
        connection = nil
        state = SQLSessionState()
        if lostState { throw DatabaseError.sessionLost }
        return try await openConnection()
    }

    /// Doesn't wait for a running query: it is stopped and its caller gets an error.
    public func close() async {
        target = nil
        runTask?.cancel()
        runTask = nil
        client = nil
        guard let connection else { return }
        self.connection = nil
        let pids = runningBackendPIDs
        if let owner, !pids.isEmpty { Task { await owner.cancelBackends(pids) } }
        try? await connection.close()
    }

    /// Leases a pooled connection, or takes the dedicated one for itself, and maps
    /// whatever goes wrong.
    private func withConnection<T: Sendable>(
        _ body: (PostgresConnection, Int) async throws -> T
    ) async throws -> T {
        do {
            if owner == nil {
                guard let client else { throw DatabaseError.notConnected }
                return try await client.withConnection { try await tracked(on: $0, body) }
            }
            await lock()
            defer { unlock() }
            return try await tracked(on: try await liveConnection(), body)
        } catch let error as DatabaseError {
            throw error
        } catch is CancellationError {
            throw DatabaseError.cancelled
        } catch let error as PSQLError where error.serverInfo?[.sqlState] == "57014" {
            throw DatabaseError.cancelled
        } catch let error as PSQLError {
            throw DatabaseError.queryFailed(Self.queryErrorMessage(error))
        }
    }

    /// Runs `body` so that cancelling the task cancels its query on the server, and
    /// keeps the backend PID listed meanwhile for `close`.
    private func tracked<T: Sendable>(on connection: PostgresConnection,
                            _ body: (PostgresConnection, Int) async throws -> T) async throws -> T {
        var pid = backendPIDCache[connection.id]
        if pid == nil,
           let row = try? await connection.query("SELECT pg_backend_pid()", logger: Self.logger).collect().first,
           let value = try? row.decode(Int32.self) {
            pid = Int(value)
            backendPIDCache[connection.id] = pid
        }
        let backend = pid ?? 0
        runningBackendPIDs.insert(backend)
        defer { runningBackendPIDs.remove(backend) }
        let canceller = owner ?? self
        do {
            return try await withServerCancellation {
                await canceller.cancelBackends([backend])
            } _: {
                try await body(connection, backend)
            }
        } catch {
            if Task.isCancelled { await settle(connection) }
            throw error
        }
    }

    /// Takes the cancel that may still be under way, and the rest of an unread result,
    /// so neither meets the next query.
    private func settle(_ connection: PostgresConnection) async {
        // Its own task: the current one is cancelled and would get nothing sent.
        await Task { _ = try? await command("SELECT 1", on: connection) }.value
    }

    /// Sends one statement and follows what it does to the transaction. `body` reads
    /// the rows, whose errors count as the statement's.
    private func statement<T>(_ sql: String, on connection: PostgresConnection,
                              _ body: (PostgresRowSequence) async throws -> T) async throws -> T {
        do {
            let rows = try await connection.query(PostgresQuery(unsafeSQL: sql), logger: Self.logger)
            let value = try await body(rows)
            if owner != nil { state.succeeded(sql, syntax: serverSyntax) }
            return value
        } catch {
            if owner != nil, (error as? PSQLError)?.serverInfo != nil { state.rejected() }
            throw error
        }
    }

    private func command(_ sql: String, on connection: PostgresConnection) async throws {
        // Reads to the end: an error can come after the first row.
        try await statement(sql, on: connection) { rows in for try await _ in rows {} }
    }

    /// The number in the command tag, for a statement that returns no rows.
    private func affectedRows(_ sql: String, on connection: PostgresConnection) async throws -> Int? {
        do {
            let result = try await connection.query(PostgresQuery(unsafeSQL: sql), logger: Self.logger).get()
            if owner != nil { state.succeeded(sql, syntax: serverSyntax) }
            return result.metadata.rows
        } catch {
            if owner != nil, (error as? PSQLError)?.serverInfo != nil { state.rejected() }
            throw error
        }
    }

    /// Runs `body` in a transaction the server won't let write anything, when this
    /// session is a read-only one.
    private func guarded<T: Sendable>(on connection: PostgresConnection, _ body: () async throws -> T) async throws -> T {
        guard readOnly else { return try await body() }
        try await command("BEGIN READ ONLY", on: connection)
        do {
            let value = try await body()
            try await command("COMMIT", on: connection)
            return value
        } catch {
            await Task { try? await command("ROLLBACK", on: connection) }.value
            throw error
        }
    }

    // MARK: Queries

    public func execute(_ sql: String, maxRows: Int?) async throws -> QueryResult {
        try await withConnection { connection, pid in
            try await guarded(on: connection) {
                let clock = ContinuousClock()
                let start = clock.now
                // A plain INSERT/UPDATE/DELETE returns no rows — report the affected
                // count from the command tag instead.
                if SQLText.isDML(sql, syntax: serverSyntax) {
                    let affected = try await affectedRows(sql, on: connection)
                    return QueryResult(rowsAffected: affected, elapsed: clock.now - start)
                }
                var result = try await fetch(sql, maxRows: maxRows, on: connection, pid: pid)
                result.elapsed = clock.now - start
                return result
            }
        }
    }

    /// Reads up to `maxRows` rows. The protocol has no way to ask for fewer rows than
    /// the query yields, and one left unread keeps streaming, so a plain read is
    /// stopped: inside a transaction, which a cancel would fail, by fetching through a
    /// cursor, otherwise by cancelling it once there is enough.
    private func fetch(_ sql: String, maxRows: Int?, on connection: PostgresConnection,
                       pid: Int) async throws -> QueryResult {
        let canStop = SQLText.isPlainRead(sql, syntax: serverSyntax)
        if canStop, let maxRows, owner != nil, state.transaction == .open {
            let query = SQLText.withoutTerminator(sql, syntax: serverSyntax)
            try await command("DECLARE tessera_rows NO SCROLL CURSOR FOR \(query)", on: connection)
            let result = try await statement("FETCH FORWARD \(maxRows + 1) FROM tessera_rows", on: connection) {
                try await collect($0, maxRows: maxRows)
            }
            try await command("CLOSE tessera_rows", on: connection)
            return result
        }
        let result = try await statement(sql, on: connection) { try await collect($0, maxRows: maxRows) }
        if canStop, result.isTruncated { await stop(pid: pid, on: connection) }
        return result
    }

    private func collect(_ rows: PostgresRowSequence, maxRows: Int?) async throws -> QueryResult {
        // The RowDescription arrives before any DataRow, so the shape is known even for
        // a query matching nothing.
        let columns = rows.columns.map(Self.descriptor)
        var resultRows: [[Cell]] = []
        var truncated = false
        for try await row in rows {
            if let maxRows, resultRows.count >= maxRows { truncated = true; break }
            resultRows.append(Self.cells(row))
        }
        // A cancelled task ends the sequence quietly, as if those were all the rows.
        try Task.checkCancellation()
        return QueryResult(columns: columns, rows: resultRows, isTruncated: truncated,
                           returnsRows: !columns.isEmpty)
    }

    /// Cancels the query whose rows are no longer read and waits for the connection
    /// to be free again.
    private func stop(pid: Int, on connection: PostgresConnection) async {
        await (owner ?? self).cancelBackends([pid])
        await settle(connection)
    }

    public func stream(_ sql: String, batchSize: Int, into sink: RowSink) async throws {
        let batchSize = max(1, batchSize)
        try await withConnection { connection, pid in
            try await guarded(on: connection) {
                // DML has no result set; deliver an empty header so the sink can still
                // produce a valid (empty) file.
                if SQLText.isDML(sql, syntax: serverSyntax) {
                    _ = try await affectedRows(sql, on: connection)
                    try sink.begin(columns: [])
                    try sink.finish()
                    return
                }
                do {
                    try await statement(sql, on: connection) { rows in
                        try sink.begin(columns: rows.columns.map(Self.descriptor))
                        var batch: [[Cell]] = []
                        batch.reserveCapacity(batchSize)
                        for try await row in rows {
                            batch.append(Self.cells(row))
                            if batch.count >= batchSize {
                                try sink.write(batch)
                                batch.removeAll(keepingCapacity: true)
                            }
                        }
                        try Task.checkCancellation()
                        if !batch.isEmpty { try sink.write(batch) }
                        try sink.finish()
                    }
                } catch where (error as? PSQLError)?.serverInfo == nil {
                    // The sink gave up (disk full, export stopped): the query has no
                    // reader left. In an open transaction it is left to run out.
                    if state.transaction == .none { await stop(pid: pid, on: connection) }
                    throw error
                }
            }
        }
    }

    private func cancelBackends(_ pids: Set<Int>) async {
        guard let client else { return }
        let pids = pids.filter { $0 != 0 }
        guard !pids.isEmpty else { return }
        _ = try? await client.withConnection { connection in
            for pid in pids {
                _ = try await connection.query("SELECT pg_cancel_backend(\(unescaped: String(pid)))",
                                               logger: Self.logger)
            }
        }
    }

    @discardableResult
    public func executeTransaction(_ steps: [TransactionStep]) async throws -> [Int?] {
        guard !steps.isEmpty else { return [] }
        return try await withConnection { connection, _ in
            // A BEGIN inside the user's own transaction would be ignored, and the
            // COMMIT would end it for them.
            let nested = owner != nil && state.transaction != .none
            try await command(nested ? "SAVEPOINT tessera_edit" : "BEGIN", on: connection)
            do {
                var counts: [Int?] = []
                for step in steps {
                    let count = try await affectedRows(step.sql, on: connection)
                    if let expected = step.expectedRows, let count, count > expected {
                        throw DatabaseError.tooManyRows(expected: expected, actual: count, statement: step.sql)
                    }
                    counts.append(count)
                }
                try await command(nested ? "RELEASE SAVEPOINT tessera_edit" : "COMMIT", on: connection)
                return counts
            } catch {
                // Its own task: a cancelled one would send nothing.
                await Task {
                    try? await command(nested ? "ROLLBACK TO SAVEPOINT tessera_edit" : "ROLLBACK", on: connection)
                }.value
                throw error
            }
        }
    }

    public func transactionState() async -> TransactionState {
        connection?.isClosed == false ? state.transaction : .none
    }

    public func holdsState() async -> Bool { !state.isDisposable }

    public func syntax() async -> SQLSyntax? { serverSyntax }

    /// What went wrong short of the server's own answer. The library's description only
    /// says that it won't tell.
    private static func transportMessage(_ error: Error) -> String {
        let cause = (error as? PSQLError)?.underlying ?? error
        guard let failed = cause as? NIOConnectionError else {
            return (cause as? PSQLError).map { String(describing: $0.code) } ?? String(describing: cause)
        }
        if let refusal = failed.connectionErrors.first {
            return "\(failed.host):\(failed.port): \(refusal.error)"
        }
        return "\(failed.host): \(failed.dnsAError ?? failed.dnsAAAAError ?? error)"
    }

    /// PostgresNIO's `PSQLError.description` is deliberately generic (to avoid
    /// leaking data in logs). Pull the real server message/detail/hint out of it.
    private static func queryErrorMessage(_ error: Error) -> String {
        guard let psql = error as? PSQLError, let info = psql.serverInfo else {
            return transportMessage(error)
        }
        var line = ""
        if let severity = info[.localizedSeverity] { line += "\(severity): " }
        line += info[.message] ?? "query failed"
        if let detail = info[.detail] { line += "\nDETAIL: \(detail)" }
        if let hint = info[.hint] { line += "\nHINT: \(hint)" }
        if let state = info[.sqlState] { line += "\n(SQLSTATE \(state))" }
        return line
    }

    public func serverVersion() async throws -> String {
        let result = try await execute("SHOW server_version", maxRows: nil)
        let raw = result.rows.first?.first?.text ?? ""
        return raw.split(separator: " ").first.map(String.init) ?? raw
    }

    // MARK: Schema

    /// Reads the catalog rather than `information_schema`, which leaves out keys the
    /// role has no write privilege on, materialized views, and which schema a foreign
    /// key points to when constraint names repeat.
    public func fetchSchema() async throws -> DatabaseTree {
        guard let target else { throw DatabaseError.notConnected }
        let visible = """
            c.relkind IN ('r', 'p', 'v', 'm', 'f')
            AND n.nspname NOT IN ('pg_catalog', 'information_schema')
            AND n.nspname !~ '^pg_(toast|temp)' AND has_schema_privilege(n.oid, 'USAGE')
            """
        let relations = try await execute("""
            SELECT c.oid::bigint, n.nspname, c.relname, c.relkind::text, c.reltuples::bigint
            FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            WHERE \(visible) ORDER BY n.nspname, c.relname
            """, maxRows: nil)
        let attributes = try await execute("""
            SELECT a.attrelid::bigint, a.attnum::int, a.attname,
                   pg_catalog.format_type(a.atttypid, NULL), a.attnotnull,
                   pg_catalog.pg_get_expr(d.adbin, d.adrelid)
            FROM pg_catalog.pg_attribute a
            JOIN pg_catalog.pg_class c ON c.oid = a.attrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            WHERE a.attnum > 0 AND NOT a.attisdropped AND \(visible)
            ORDER BY a.attrelid, a.attnum
            """, maxRows: nil)
        // Postgres 10 and later.
        let identities = try? await execute("""
            SELECT attrelid::bigint, attnum::int FROM pg_catalog.pg_attribute
            WHERE attidentity <> '' AND NOT attisdropped
            """, maxRows: nil)
        // Postgres 12 and later.
        let generated = try? await execute("""
            SELECT attrelid::bigint, attnum::int FROM pg_catalog.pg_attribute
            WHERE attgenerated <> '' AND NOT attisdropped
            """, maxRows: nil)
        let constraints = try await execute("""
            SELECT conrelid::bigint, contype::text, conkey::int[]::text, confrelid::bigint, confkey::int[]::text
            FROM pg_catalog.pg_constraint WHERE contype IN ('p', 'f') AND conrelid <> 0
            """, maxRows: nil)
        let indexes = try await fetchIndexColumns()

        struct ColumnKey: Hashable { let table: UInt32; let number: Int }
        func oid(_ cell: Cell) -> UInt32 { cell.text.flatMap(UInt32.init) ?? 0 }
        func number(_ cell: Cell) -> Int { cell.text.flatMap(Int.init) ?? 0 }
        func numbers(_ cell: Cell) -> [Int] {
            (cell.text ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        }

        var names: [UInt32: (schema: String, table: String)] = [:]
        for row in relations.rows { names[oid(row[0])] = (row[1].text ?? "", row[2].text ?? "") }
        var columnNames: [ColumnKey: String] = [:]
        for row in attributes.rows {
            columnNames[ColumnKey(table: oid(row[0]), number: number(row[1]))] = row[2].text
        }
        let suppliedColumns = Set(((identities?.rows ?? []) + (generated?.rows ?? [])).map {
            ColumnKey(table: oid($0[0]), number: number($0[1]))
        })

        var primaryKeys: Set<ColumnKey> = []
        var foreignKeys: Set<ColumnKey> = []
        var references: [ColumnKey: ForeignKeyTarget] = [:]
        for row in constraints.rows {
            let keys = numbers(row[2]).map { ColumnKey(table: oid(row[0]), number: $0) }
            guard row[1].text == "f" else {
                primaryKeys.formUnion(keys)
                continue
            }
            foreignKeys.formUnion(keys)
            // Following a single column of a composite key would filter to the wrong
            // rows, so only single-column keys get a target.
            let target = oid(row[3])
            guard keys.count == 1, let key = keys.first, references[key] == nil,
                  let table = names[target],
                  let column = numbers(row[4]).first.flatMap({ columnNames[ColumnKey(table: target, number: $0)] })
            else { continue }
            references[key] = ForeignKeyTarget(schema: table.schema, table: table.table, column: column)
        }

        var columnsByTable: [UInt32: [SchemaColumn]] = [:]
        for row in attributes.rows {
            let table = oid(row[0])
            let key = ColumnKey(table: table, number: number(row[1]))
            columnsByTable[table, default: []].append(SchemaColumn(
                name: row[2].text ?? "",
                dataType: row[3].text ?? "",
                isPrimaryKey: primaryKeys.contains(key),
                isForeignKey: foreignKeys.contains(key),
                isNullable: row[4].text == "false",
                isAutoIncrement: (row[5].text ?? "").hasPrefix("nextval(") || suppliedColumns.contains(key),
                references: references[key]))
        }

        var indexesByTable: [UInt32: [SchemaIndex]] = [:]
        for row in indexes.rows {
            let table = oid(row[0])
            let name = row[1].text ?? "", column = Self.unquoted(row[3].text ?? "")
            if let last = indexesByTable[table]?.indices.last, indexesByTable[table]?[last].name == name {
                indexesByTable[table]?[last].columns.append(column)
            } else {
                indexesByTable[table, default: []].append(
                    SchemaIndex(name: name, columns: [column], isUnique: row[2].text == "true"))
            }
        }

        var namespaces: [SchemaNamespace] = []
        for row in relations.rows {
            let id = oid(row[0]), schema = row[1].text ?? ""
            let isView = ["v", "m"].contains(row[3].text ?? "")
            // The planner's estimate: free to read and accurate enough for a badge.
            // -1 means never analyzed.
            let estimate = row[4].text.flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil }
            var table = SchemaTable(name: row[2].text ?? "", kind: isView ? .view : .table,
                                    columns: columnsByTable[id] ?? [], indexes: indexesByTable[id] ?? [],
                                    approximateRowCount: isView ? nil : estimate, serverID: id)
            if row[3].text == "m" { table.isMaterialized = true }
            if namespaces.last?.name == schema {
                namespaces[namespaces.count - 1].tables.append(table)
            } else {
                namespaces.append(SchemaNamespace(name: schema, tables: [table]))
            }
        }
        return DatabaseTree(databaseName: target.profile.database, schemas: namespaces)
    }

    /// One row per key column: table, index, uniqueness, column or expression.
    private func fetchIndexColumns() async throws -> QueryResult {
        func query(keyColumns: String) -> String {
            """
            SELECT i.indrelid::bigint, c.relname, i.indisunique,
                   pg_catalog.pg_get_indexdef(i.indexrelid, k, true)
            FROM pg_catalog.pg_index i
            JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            CROSS JOIN LATERAL generate_series(1, i.\(keyColumns)) k
            WHERE n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_(toast|temp)'
            ORDER BY i.indrelid, c.relname, k
            """
        }
        // `indnatts` also counts INCLUDE columns; what tells them apart came with 11.
        do { return try await execute(query(keyColumns: "indnkeyatts"), maxRows: nil) } catch {
            return try await execute(query(keyColumns: "indnatts"), maxRows: nil)
        }
    }

    // MARK: - Helpers

    private static func unquoted(_ identifier: String) -> String {
        guard identifier.count > 1, identifier.hasPrefix("\""), identifier.hasSuffix("\"") else { return identifier }
        return identifier.dropFirst().dropLast().replacingOccurrences(of: "\"\"", with: "\"")
    }

    static func descriptor(_ column: PostgresColumn) -> ColumnDescriptor {
        ColumnDescriptor(name: column.name, typeName: typeName(column.dataType),
                         origin: column.tableOID == 0 ? nil : .id(UInt32(bitPattern: column.tableOID)))
    }

    private static func cells(_ row: PostgresRow) -> [Cell] {
        var cells: [Cell] = []
        cells.reserveCapacity(row.count)
        for cell in row { cells.append(Cell(stringify(cell))) }
        return cells
    }

    private static func makeConnectionTLS(_ mode: TLSMode) throws -> PostgresConnection.Configuration.TLS {
        guard let configuration = tlsConfiguration(for: mode) else { return .disable }
        let context = try NIOSSLContext(configuration: configuration)
        return mode == .prefer ? .prefer(context) : .require(context)
    }

    private static func makeTLS(_ mode: TLSMode) -> PostgresClient.Configuration.TLS {
        guard let configuration = tlsConfiguration(for: mode) else { return .disable }
        return mode == .prefer ? .prefer(configuration) : .require(configuration)
    }

    /// libpq semantics: `prefer` and `require` only encrypt, `verify-ca` checks the
    /// chain, `verify-full` also the hostname. NIOSSL defaults to full
    /// verification, which made `require` reject self-signed server certificates.
    static func tlsConfiguration(for mode: TLSMode) -> TLSConfiguration? {
        var configuration = TLSConfiguration.makeClientConfiguration()
        switch mode {
        case .disable: return nil
        case .prefer, .require: configuration.certificateVerification = .none
        case .verifyCA: configuration.certificateVerification = .noHostnameVerification
        case .verifyFull: configuration.certificateVerification = .fullVerification
        }
        return configuration
    }

    /// Shared ISO-8601 style for timestamp/date cells (see `binaryText`).
    static let iso8601Style = Date.ISO8601FormatStyle()

    /// Renders a cell to display text. `nil` means SQL NULL. PostgresNIO requests
    /// every result column in binary format, so decoding is driven by the column's
    /// Postgres type (see `PostgresBinaryText.swift`); a text-format cell is
    /// already the server's own rendering.
    private static func stringify(_ cell: PostgresCell) -> String? {
        guard let buffer = cell.bytes else { return nil }
        if cell.format == .text {
            return buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes)
                ?? byteaHex(buffer.readableBytesView)
        }
        return binaryText(cell.dataType, buffer)
    }

    private static func typeName(_ dataType: PostgresDataType) -> String {
        String(describing: dataType)
    }

    // MARK: Binary value formatting (internal for tests)

    /// Raw bytes → Postgres hex output (`\x0a1b…`), the same text psql shows and
    /// a valid bytea literal, so an edited cell round-trips.
    static func byteaHex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = [UInt8(ascii: "\\"), UInt8(ascii: "x")]
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Microseconds since midnight → `HH:mm:ss[.ffffff]`, fraction only when
    /// nonzero and with trailing zeros trimmed — matching psql's text output.
    static func timeOfDay(micros: Int64) -> String {
        let totalSeconds = micros / 1_000_000
        let fraction = Int(micros % 1_000_000)
        var text = String(format: "%02d:%02d:%02d",
                          totalSeconds / 3600, (totalSeconds / 60) % 60, totalSeconds % 60)
        if fraction != 0 {
            var digits = String(format: "%06d", fraction)
            while digits.hasSuffix("0") { digits.removeLast() }
            text += "." + digits
        }
        return text
    }

    /// Display offset (already sign-flipped from the wire) → `±HH[:MM]`.
    static func zoneOffset(seconds: Int) -> String {
        let sign = seconds < 0 ? "-" : "+"
        let magnitude = abs(seconds)
        let hours = magnitude / 3600
        let minutes = (magnitude / 60) % 60
        return minutes == 0 ? String(format: "%@%02d", sign, hours)
                            : String(format: "%@%02d:%02d", sign, hours, minutes)
    }

    /// Postgres-style interval text (`1 year 2 mons 3 days 04:05:06`), zero
    /// components omitted; a zero interval renders as `00:00:00`.
    static func intervalText(micros: Int64, days: Int, months: Int) -> String {
        var parts: [String] = []
        let years = months / 12
        let restMonths = months % 12
        if years != 0 { parts.append("\(years) year\(abs(years) == 1 ? "" : "s")") }
        if restMonths != 0 { parts.append("\(restMonths) mon\(abs(restMonths) == 1 ? "" : "s")") }
        if days != 0 { parts.append("\(days) day\(abs(days) == 1 ? "" : "s")") }
        if micros != 0 || parts.isEmpty {
            let sign = micros < 0 ? "-" : ""
            parts.append(sign + timeOfDay(micros: abs(micros)))
        }
        return parts.joined(separator: " ")
    }
}
