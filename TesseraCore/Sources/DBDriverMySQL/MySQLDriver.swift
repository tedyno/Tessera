import Foundation
import DBKit
import MySQLNIO
import NIOCore
import NIOPosix
import NIOSSL
import Logging

/// MySQL implementation of `DatabaseDriver`, built on MySQLNIO. MySQLNIO has no
/// modern async pool, so this holds a single `MySQLConnection` and bridges its
/// `EventLoopFuture` API to async/await. One instance serves the session's browsing;
/// every console asks it for a `dedicatedSession`.
public actor MySQLDriver: DatabaseDriver {
    private struct Target: Sendable {
        var profile: ConnectionProfile
        var secrets: Secrets
        var endpoint: NetworkEndpoint
    }

    private var connection: MySQLConnection?
    private var target: Target?
    /// What `KILL QUERY` is aimed at.
    private var connectionID: Int?
    private let readOnly: Bool
    private var state = SQLSessionState()
    private var serverSyntax = SQLSyntax.mysql
    /// The `sql_select_limit` the connection currently has.
    private var selectLimit: Int?

    // Serializes access to the single connection: actor reentrancy would otherwise
    // let a second execute() interleave with a first at its `await`.
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() { readOnly = false }
    private init(readOnly: Bool) { self.readOnly = readOnly }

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
        await close()
        target = Target(profile: profile, secrets: secrets, endpoint: endpoint)
        do {
            _ = try await openConnection()
        } catch {
            await close()
            throw error
        }
    }

    public func dedicatedSession(readOnly: Bool) async throws -> any DatabaseDriver {
        guard let target else { throw DatabaseError.notConnected }
        let driver = MySQLDriver(readOnly: readOnly)
        try await driver.connect(profile: target.profile, secrets: target.secrets, endpoint: target.endpoint)
        return driver
    }

    private func openConnection() async throws -> MySQLConnection {
        guard let target else { throw DatabaseError.notConnected }
        let connection = try await Self.open(target)
        do {
            // MySQLNIO asks for a collation only MySQL 8 knows. Any other server quietly
            // falls back to its own default, often latin1: text came back with question
            // marks and was stored garbled.
            try await Self.send("SET NAMES utf8mb4", on: connection)
            if readOnly { try await Self.send("SET SESSION TRANSACTION READ ONLY", on: connection) }
            var settings: [String?] = []
            let query = MySQLTextQuery(.query("SELECT CONNECTION_ID(), @@sql_mode"), onRow: { row in
                settings = row.map { $0.map { String(buffer: $0) } }
            })
            try await connection.send(query, logger: Self.driverLogger).get()
            connectionID = settings.first?.flatMap { Int($0) }
            serverSyntax = Self.syntax(kind: target.profile.kind, sqlMode: settings.last.flatMap { $0 } ?? "")
        } catch {
            try? await connection.close().get()
            throw DatabaseError.connectionFailed(Self.message(for: error))
        }
        state = SQLSessionState()
        selectLimit = nil
        self.connection = connection
        return connection
    }

    private static func open(_ target: Target) async throws -> MySQLConnection {
        let mode = target.profile.tlsMode
        let connection: MySQLConnection
        do {
            connection = try await connect(to: target, at: resolve(target.endpoint)[...])
        } catch {
            throw DatabaseError.connectionFailed(message(for: error))
        }
        // MySQLNIO carries on in plain text when the server offers no TLS.
        if mode != .disable, mode != .prefer {
            let encrypted: Void? = try? await connection.channel.pipeline
                .containsHandler(type: NIOSSLClientHandler.self).get()
            guard encrypted != nil else {
                try? await connection.close().get()
                throw DatabaseError.connectionFailed("The server does not support TLS, which this connection requires.")
            }
        }
        return connection
    }

    /// The user name to log in with — for an account without a password, followed by the
    /// rest of the login packet.
    ///
    /// The server lets such an account in only when the client sends an empty
    /// authentication response, but MySQLNIO always sends a digest to the plugin MySQL 8
    /// defaults to, which turned away every `root` of a fresh Homebrew install. The packet
    /// is NUL-separated and the server ignores what follows its last field, so the fields
    /// given here replace the ones MySQLNIO appends. An account that uses another plugin
    /// makes the server ask again, and MySQLNIO answers that one right.
    private static func loginName(for target: Target) -> String {
        let name = target.profile.username
        guard target.secrets.databasePassword?.isEmpty ?? true else { return name }
        let emptyResponse = "\0"   // its length, zero
        return name + "\0" + emptyResponse + target.profile.database + "\0" + "caching_sha2_password"
    }

    /// `localhost` is `::1` first, while a server often listens on 127.0.0.1 only, so an
    /// address nobody answers on gives way to the next one.
    private static func connect(to target: Target, at addresses: ArraySlice<SocketAddress>) async throws -> MySQLConnection {
        guard let address = addresses.first else {
            throw DatabaseError.connectionFailed("No address found for “\(target.endpoint.host)”.")
        }
        do {
            // The shared singleton group, so no per-connection threads leak.
            return try await MySQLConnection.connect(
                to: address,
                username: loginName(for: target),
                database: target.profile.database,
                password: target.secrets.databasePassword,
                tlsConfiguration: makeTLS(target.profile.tlsMode),
                serverHostname: NetworkEndpoint.tlsServerName(for: target.profile.host),
                logger: driverLogger,
                on: MultiThreadedEventLoopGroup.singleton.next()
            ).get()
        } catch where addresses.count > 1 && isUnreachable(error) && !Task.isCancelled {
            return try await connect(to: target, at: addresses.dropFirst())
        }
    }

    /// Nobody picked up — as opposed to a server that answered and refused.
    private static func isUnreachable(_ error: Error) -> Bool {
        if case ChannelError.connectTimeout = error { return true }
        guard let code = (error as? IOError)?.errnoCode else { return false }
        return [ECONNREFUSED, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, ETIMEDOUT, EADDRNOTAVAIL].contains(code)
    }

    /// Every address of the host, in the order the system prefers. Name resolution
    /// blocks, so it runs off the cooperative pool.
    private static func resolve(_ endpoint: NetworkEndpoint) async throws -> [SocketAddress] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var list: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(endpoint.host, String(endpoint.port), &hints, &list)
                defer { if let list { freeaddrinfo(list) } }
                guard status == 0 else {
                    return continuation.resume(throwing: DatabaseError.connectionFailed(
                        "“\(endpoint.host)”: \(String(cString: gai_strerror(status)))"))
                }
                var addresses: [SocketAddress] = []
                for info in sequence(first: list, next: { $0?.pointee.ai_next }) {
                    guard let info = info?.pointee, let raw = UnsafeRawPointer(info.ai_addr) else { break }
                    let address: SocketAddress? = switch info.ai_family {
                    case AF_INET: SocketAddress(raw.load(as: sockaddr_in.self), host: endpoint.host)
                    case AF_INET6: SocketAddress(raw.load(as: sockaddr_in6.self), host: endpoint.host)
                    default: nil
                    }
                    if let address, !addresses.contains(address) { addresses.append(address) }
                }
                continuation.resume(returning: addresses)
            }
        }
    }

    /// The open connection, replacing one the server dropped — but not silently when
    /// something of the user's went down with it.
    private func liveConnection() async throws -> MySQLConnection {
        guard target != nil else { throw DatabaseError.notConnected }
        if let connection, !connection.isClosed { return connection }
        let lostState = connection != nil && !state.isDisposable
        connection = nil
        state = SQLSessionState()
        if lostState { throw DatabaseError.sessionLost }
        return try await openConnection()
    }

    /// Doesn't wait for a running statement: it is stopped and its caller gets an error.
    public func close() async {
        let connection = self.connection
        let wasBusy = busy
        let killTarget = target, id = connectionID
        self.connection = nil
        target = nil
        connectionID = nil
        guard let connection else { return }
        if wasBusy, let killTarget, let id {
            Task { await Self.kill("KILL \(id)", at: killTarget) }
        }
        try? await connection.close().get()
    }

    // MARK: Statements

    /// Runs one statement, keeping the session state and the error mapping in one place.
    @discardableResult
    private func send(_ sql: String, on connection: MySQLConnection,
                      onColumns: @escaping ([MySQLTextQuery.Column]) -> Void = { _ in },
                      onRow: @escaping ([ByteBuffer?]) -> Void = { _ in }) async throws -> MySQLTextQuery.Outcome {
        guard sql.utf8.count < MySQLTextQuery.maxPacketPayload - 1 else {
            throw DatabaseError.queryFailed("The statement is longer than 16 MB, the most one packet can carry.")
        }
        let query = MySQLTextQuery(.query(sql), onColumns: onColumns, onRow: onRow)
        do {
            try Task.checkCancellation()
            try await withServerCancellation { await self.killRunningQuery() } _: {
                try await connection.send(query, logger: Self.driverLogger).get()
            }
        } catch {
            if state.transaction != .none, !connection.isClosed {
                // A deadlock ends the transaction, most other errors don't: ask.
                let ping = MySQLTextQuery(.ping)
                if (try? await connection.send(ping, logger: Self.driverLogger).get()) != nil {
                    state.rejected(serverState: ping.outcome.transaction)
                }
            }
            throw Self.queryError(error)
        }
        state.succeeded(sql, syntax: serverSyntax, serverState: query.outcome.transaction)
        return query.outcome
    }

    @discardableResult
    private static func send(_ sql: String, on connection: MySQLConnection) async throws -> MySQLTextQuery.Outcome {
        let query = MySQLTextQuery(.query(sql))
        try await connection.send(query, logger: driverLogger).get()
        return query.outcome
    }

    /// Has the server stop a SELECT after `limit` rows rather than sending all of them.
    /// It only affects statements without a LIMIT of their own.
    private func setSelectLimit(_ limit: Int?, for sql: String, on connection: MySQLConnection) async throws {
        var limit = limit
        if !SQLText.isRead(sql, syntax: serverSyntax) {
            // A plan has to be that of the query as written. Nothing else minds the limit.
            guard ["EXPLAIN", "ANALYZE", "DESCRIBE", "DESC"]
                .contains(SQLText.leadingKeyword(sql, syntax: serverSyntax)) else { return }
            limit = nil
        }
        guard limit != selectLimit else { return }
        do {
            try await Self.send("SET SESSION sql_select_limit = \(limit.map(String.init) ?? "DEFAULT")", on: connection)
        } catch {
            throw Self.queryError(error)
        }
        selectLimit = limit
    }

    public func execute(_ sql: String, maxRows: Int?) async throws -> QueryResult {
        await lock()
        defer { unlock() }
        let connection = try await liveConnection()
        // One more than asked for tells a full page from a cut-off one.
        try await setSelectLimit(maxRows.map { $0 + 1 }, for: sql, on: connection)
        let clock = ContinuousClock()
        let start = clock.now
        let rows = RowCollector(limit: maxRows)
        let outcome = try await send(sql, on: connection,
                                     onColumns: { rows.columns = $0 }, onRow: { rows.append($0) })
        return QueryResult(columns: outcome.columns.map(Self.descriptor), rows: rows.rows,
                           rowsAffected: outcome.returnedRows ? nil : outcome.affectedRows,
                           elapsed: clock.now - start, isTruncated: rows.isTruncated,
                           returnsRows: outcome.returnedRows)
    }

    public func stream(_ sql: String, batchSize: Int, into sink: RowSink) async throws {
        await lock()
        defer { unlock() }
        let connection = try await liveConnection()
        try await setSelectLimit(nil, for: sql, on: connection)
        let writer = SinkWriter(sink: sink, batchSize: max(1, batchSize)) {
            // The rest of the rows would otherwise keep coming with nowhere to go.
            Task { await self.killRunningQuery() }
        }
        do {
            let outcome = try await send(sql, on: connection,
                                         onColumns: { writer.begin($0) }, onRow: { writer.append($0) })
            // Over or not, a stop still on its way would hit the next statement.
            await writer.stopping?.value
            if !outcome.returnedRows { writer.begin([]) }
        } catch {
            await writer.stopping?.value
            throw writer.failure ?? error
        }
        try writer.finish()
    }

    /// Collects up to `limit` rows and only counts on from there. Confined to the
    /// connection's event loop until the statement completed.
    private final class RowCollector: @unchecked Sendable {
        var columns: [MySQLTextQuery.Column] = []
        private(set) var rows: [[Cell]] = []
        private(set) var isTruncated = false
        private let limit: Int

        init(limit: Int?) { self.limit = limit ?? .max }

        func append(_ values: [ByteBuffer?]) {
            guard rows.count < limit else { isTruncated = true; return }
            rows.append(MySQLDriver.cells(values, columns: columns))
        }
    }

    /// Feeds a sink from the event loop. Confined to it like `RowCollector`. The first
    /// error stops the writing and is rethrown once the statement ended.
    private final class SinkWriter: @unchecked Sendable {
        private let sink: RowSink
        private let batchSize: Int
        private let onFailure: () -> Task<Void, Never>
        private var columns: [MySQLTextQuery.Column] = []
        private var batch: [[Cell]] = []
        private(set) var failure: Error?
        private(set) var stopping: Task<Void, Never>?

        init(sink: RowSink, batchSize: Int, onFailure: @escaping () -> Task<Void, Never>) {
            self.sink = sink
            self.batchSize = batchSize
            self.onFailure = onFailure
        }

        func begin(_ columns: [MySQLTextQuery.Column]) {
            self.columns = columns
            attempt { try sink.begin(columns: columns.map(MySQLDriver.descriptor)) }
        }

        func append(_ values: [ByteBuffer?]) {
            guard failure == nil else { return }
            batch.append(MySQLDriver.cells(values, columns: columns))
            guard batch.count >= batchSize else { return }
            attempt { try sink.write(batch) }
            batch.removeAll(keepingCapacity: true)
        }

        func finish() throws {
            if let failure { throw failure }
            if !batch.isEmpty { try sink.write(batch) }
            try sink.finish()
        }

        private func attempt(_ work: () throws -> Void) {
            do { try work() } catch {
                failure = error
                stopping = onFailure()
            }
        }
    }

    @discardableResult
    public func executeTransaction(_ steps: [TransactionStep]) async throws -> [Int?] {
        guard !steps.isEmpty else { return [] }
        await lock()
        defer { unlock() }
        let connection = try await liveConnection()
        // Starting a transaction would commit the one the user has open.
        let nested = state.transaction != .none
        try await send(nested ? "SAVEPOINT tessera_edit" : "START TRANSACTION", on: connection)
        do {
            var counts: [Int?] = []
            for step in steps {
                let outcome = try await send(step.sql, on: connection)
                let count = outcome.matchedRows ?? outcome.affectedRows
                if let expected = step.expectedRows, let count, count > expected {
                    throw DatabaseError.tooManyRows(expected: expected, actual: count, statement: step.sql)
                }
                counts.append(count)
            }
            try await send(nested ? "RELEASE SAVEPOINT tessera_edit" : "COMMIT", on: connection)
            return counts
        } catch {
            // Its own task: a cancelled one would send nothing.
            await Task {
                _ = try? await send(nested ? "ROLLBACK TO SAVEPOINT tessera_edit" : "ROLLBACK", on: connection)
            }.value
            throw error
        }
    }

    public func transactionState() async -> TransactionState {
        connection?.isClosed == false ? state.transaction : .none
    }

    public func holdsState() async -> Bool { !state.isDisposable }

    public func syntax() async -> SQLSyntax? { serverSyntax }

    /// Opens a short-lived second connection and issues `KILL QUERY` — the busy
    /// primary connection can't carry the request itself.
    private func killRunningQuery() async {
        guard busy, let connectionID, let target else { return }
        await Self.kill("KILL QUERY \(connectionID)", at: target)
    }

    private static func kill(_ statement: String, at target: Target) async {
        guard let killer = try? await open(target) else { return }
        _ = try? await send(statement, on: killer)
        try? await killer.close().get()
    }

    public func serverVersion() async throws -> String {
        let result = try await execute("SELECT VERSION()", maxRows: nil)
        return result.rows.first?.first?.text ?? "unknown"
    }

    // MARK: Schema

    /// Going by `information_schema.columns.extra`. `DEFAULT_GENERATED` only marks a
    /// default that is an expression; such a column takes values.
    static func isSupplied(byServer extra: String) -> Bool {
        let extra = extra.uppercased()
        return ["AUTO_INCREMENT", "VIRTUAL GENERATED", "STORED GENERATED", "PERSISTENT"].contains(where: extra.contains)
    }

    public func fetchSchema() async throws -> DatabaseTree {
        guard let database = target?.profile.database else { throw DatabaseError.notConnected }

        // table_rows is the storage engine's estimate (exact only for MyISAM);
        // the sidebar badge just needs the magnitude.
        let tables = try await execute("""
            SELECT table_name, table_type, table_rows FROM information_schema.tables
            WHERE table_schema = DATABASE() ORDER BY table_name
            """, maxRows: nil)
        let columns = try await execute("""
            SELECT table_name, column_name, data_type, is_nullable, column_key, extra
            FROM information_schema.columns
            WHERE table_schema = DATABASE()
            ORDER BY table_name, ordinal_position
            """, maxRows: nil)
        let foreignKeysResult = try await execute("""
            SELECT table_name, column_name, referenced_table_schema,
                   referenced_table_name, referenced_column_name, constraint_name
            FROM information_schema.key_column_usage
            WHERE table_schema = DATABASE() AND referenced_table_name IS NOT NULL
            """, maxRows: nil)
        let statistics = try await execute("""
            SELECT table_name, index_name, non_unique, column_name, seq_in_index
            FROM information_schema.statistics
            WHERE table_schema = DATABASE()
            ORDER BY table_name, index_name, seq_in_index
            """, maxRows: nil)

        var foreignKeys: Set<String> = []
        var references: [String: ForeignKeyTarget] = [:]
        // One row per column of a composite key; a single column of one filters to the
        // wrong rows, so only single-column keys keep a target.
        var constraintColumns: [String: Int] = [:]
        var pathForConstraint: [String: [String]] = [:]
        for row in foreignKeysResult.rows where row.count >= 2 {
            let path = "\(row[0].text ?? "").\(row[1].text ?? "")"
            foreignKeys.insert(path)
            guard row.count >= 6, let table = row[3].text, let column = row[4].text else { continue }
            let constraint = "\(row[0].text ?? "").\(row[5].text ?? "")"
            constraintColumns[constraint, default: 0] += 1
            pathForConstraint[constraint, default: []].append(path)
            references[path] = ForeignKeyTarget(schema: row[2].text ?? database,
                                                table: table, column: column)
        }
        for (constraint, count) in constraintColumns where count > 1 {
            for path in pathForConstraint[constraint] ?? [] { references[path] = nil }
        }

        var columnsByTable: [String: [SchemaColumn]] = [:]
        for row in columns.rows where row.count >= 6 {
            let table = row[0].text ?? ""
            let name = row[1].text ?? ""
            columnsByTable[table, default: []].append(
                SchemaColumn(
                    name: name,
                    dataType: row[2].text ?? "",
                    isPrimaryKey: (row[4].text ?? "") == "PRI",
                    isForeignKey: foreignKeys.contains("\(table).\(name)"),
                    isNullable: (row[3].text ?? "YES") == "YES",
                    isAutoIncrement: Self.isSupplied(byServer: row[5].text ?? ""),
                    references: references["\(table).\(name)"]))
        }

        // Aggregate index columns (ordered by seq_in_index) per (table, index).
        struct IndexKey: Hashable { let table: String; let index: String }
        var indexColumns: [IndexKey: [String]] = [:]
        var indexUnique: [IndexKey: Bool] = [:]
        var indexOrder: [String: [String]] = [:]
        for row in statistics.rows where row.count >= 5 {
            let table = row[0].text ?? ""
            let indexName = row[1].text ?? ""
            let key = IndexKey(table: table, index: indexName)
            if indexColumns[key] == nil {
                indexOrder[table, default: []].append(indexName)
                indexUnique[key] = (row[2].text ?? "1") == "0"
            }
            indexColumns[key, default: []].append(row[3].text ?? "")
        }

        var indexesByTable: [String: [SchemaIndex]] = [:]
        for (table, names) in indexOrder {
            indexesByTable[table] = names.map { name in
                let key = IndexKey(table: table, index: name)
                return SchemaIndex(name: name, columns: indexColumns[key] ?? [], isUnique: indexUnique[key] ?? false)
            }
        }

        var schemaTables: [SchemaTable] = []
        for row in tables.rows where row.count >= 2 {
            let name = row[0].text ?? ""
            let kind: SchemaTable.Kind = (row[1].text ?? "").uppercased().contains("VIEW") ? .view : .table
            let rowCount = row.count >= 3 ? row[2].text.flatMap(Int.init) : nil
            schemaTables.append(SchemaTable(name: name, kind: kind,
                                            columns: columnsByTable[name] ?? [],
                                            indexes: indexesByTable[name] ?? [],
                                            approximateRowCount: kind == .table ? rowCount : nil))
        }

        return DatabaseTree(databaseName: database, schemas: [SchemaNamespace(name: database, tables: schemaTables)])
    }

    // MARK: Values

    /// Character set id of data that isn't text.
    private static let binaryCharset: UInt8 = 63

    private static func isBinary(_ column: MySQLTextQuery.Column) -> Bool {
        guard column.characterSet.rawValue == binaryCharset else { return false }
        switch column.columnType {
        case .varchar, .varString, .string, .tinyBlob, .mediumBlob, .longBlob, .blob, .geometry: return true
        default: return false
        }
    }

    static func descriptor(_ column: MySQLTextQuery.Column) -> ColumnDescriptor {
        ColumnDescriptor(name: column.name,
                         typeName: typeName(for: column.columnType, isBinary: isBinary(column)),
                         origin: column.orgTable.isEmpty ? nil
                            : .name(schema: column.schema, table: column.orgTable))
    }

    /// The text protocol sends every value as text, except that binary strings and BIT
    /// arrive as their bytes; those show as `0x…` and as a number.
    static func cells(_ values: [ByteBuffer?], columns: [MySQLTextQuery.Column]) -> [Cell] {
        zip(values, columns).map { value, column in
            guard let value else { return .null }
            if column.columnType == .bit {
                return Cell(String(value.readableBytesView.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }))
            }
            return Cell(isBinary(column) ? BinaryText.hex(value.readableBytesView) : String(buffer: value))
        }
    }

    /// Friendly type name for a wire-protocol column type. `String(describing:)`
    /// yields `MYSQL_TYPE_LONG`-style names that neither read well in the grid
    /// header nor match `SQLTypes.isNumeric`'s information-schema spellings. TEXT and
    /// BLOB share their wire types, as do CHAR and BINARY; the character set tells.
    static func typeName(for type: MySQLProtocol.DataType, isBinary: Bool = false) -> String {
        switch type {
        case .decimal, .newdecimal: "decimal"
        case .tiny: "tinyint"
        case .short: "smallint"
        case .long: "int"
        case .int24: "mediumint"
        case .longlong: "bigint"
        case .float: "float"
        case .double: "double"
        case .year: "year"
        case .bit: "bit"
        case .timestamp, .timestamp2: "timestamp"
        case .date, .newdate: "date"
        case .time, .time2: "time"
        case .datetime, .datetime2: "datetime"
        case .varchar, .varString: isBinary ? "varbinary" : "varchar"
        case .string: isBinary ? "binary" : "char"
        case .enum: "enum"
        case .set: "set"
        case .tinyBlob: isBinary ? "tinyblob" : "tinytext"
        case .mediumBlob: isBinary ? "mediumblob" : "mediumtext"
        case .longBlob: isBinary ? "longblob" : "longtext"
        case .blob: isBinary ? "blob" : "text"
        case .json: "json"
        case .geometry: "geometry"
        case .null: "null"
        default: String(describing: type).lowercased()
        }
    }

    // MARK: - Helpers

    /// MySQLNIO traces every step of the handshake, which is the only way to see
    /// where a connection stalls. Off unless `TESSERA_DB_TRACE` is set, so normal
    /// runs stay quiet.
    private static let driverLogger: Logger = {
        var logger = Logger(label: "tessera.mysql")
        logger.logLevel = ProcessInfo.processInfo.environment["TESSERA_DB_TRACE"] == nil
            ? .critical : .trace
        return logger
    }()

    static func makeTLS(_ mode: TLSMode) -> TLSConfiguration? {
        var config = TLSConfiguration.makeClientConfiguration()
        switch mode {
        case .disable: return nil
        case .prefer, .require: config.certificateVerification = .none
        case .verifyCA: config.certificateVerification = .noHostnameVerification
        case .verifyFull: config.certificateVerification = .fullVerification
        }
        return config
    }

    static func syntax(kind: DatabaseKind, sqlMode: String) -> SQLSyntax {
        var syntax = kind == .mariadb ? SQLSyntax.mariadb : .mysql
        let modes = sqlMode.uppercased().split(separator: ",")
        if modes.contains("NO_BACKSLASH_ESCAPES") { syntax.backslashEscapes = false }
        if modes.contains("ANSI_QUOTES") { syntax.doubleQuotesAreStrings = false }
        return syntax
    }

    private static func queryError(_ error: Error) -> Error {
        if error is DatabaseError { return error }
        if error is CancellationError || (error as? MySQLServerError)?.isInterruption == true {
            return DatabaseError.cancelled
        }
        return DatabaseError.queryFailed(message(for: error))
    }

    private static func message(for error: Error) -> String {
        switch error {
        case DatabaseError.connectionFailed(let message), DatabaseError.queryFailed(let message): message
        case MySQLError.server(let packet): MySQLServerError(packet).description
        case let error as MySQLError: error.message
        default: String(describing: error)
        }
    }
}

extension MySQLTextQuery.Outcome {
    var transaction: TransactionState { status.contains(.SERVER_STATUS_IN_TRANS) ? .open : .none }
}
