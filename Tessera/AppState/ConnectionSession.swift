import SwiftUI
import DBKit
import DBPersistence
import DBDriverPostgres
import DBDriverMySQL
import DBDriverSQLite
import DBDriverRedis
import DBTunnel

/// Why a tab has no connection to work with, in words for the user.
struct ConnectionUnavailable: Error {
    let message: String
}

/// One live database connection: its driver (and SSH tunnel), status, server
/// version, and introspected schema. Each query tab belongs to a session, so
/// several connections (e.g. staging and production) can be live at once.
@MainActor
@Observable
final class ConnectionSession: Identifiable {
    enum Status: Hashable {
        case idle
        case connecting
        case ready
        case failed(String)
    }

    /// Identified by the profile it was opened from.
    let id: UUID
    var name: String
    var colorName: String?
    let engine: DatabaseKind
    /// Organizer folder path (workspace → … → folder), used to tell apart two
    /// connections that share a name but live in different folders.
    var location: [String] = []

    /// As much of `location` as tells this connection from others of the same name.
    var place = ConnectionPlace()

    /// Name qualified by where it lives ("db · staging").
    var qualifiedName: String {
        place.label.isEmpty ? name : "\(name) · \(place.label)"
    }
    /// Full breadcrumb including the connection name (for a tooltip).
    var pathLabel: String { (location + [name]).joined(separator: " / ") }

    private(set) var status: Status = .idle
    private(set) var serverVersion: String?
    private(set) var schema: DatabaseTree? {
        didSet { schemaGeneration &+= 1 }
    }
    /// Bumped whenever `schema` is (re)assigned. Consumers that derive expensive
    /// structures from the tree (completion engines, sidebar hashes) compare this
    /// token instead of walking or hashing the whole tree to detect change.
    private(set) var schemaGeneration = 0

    /// Completion engine over the current schema, rebuilt lazily once per schema
    /// generation — building one walks every table and column, far too much per
    /// keystroke or per query run.
    var completionEngine: SQLCompletionEngine {
        if cachedEngineGeneration != schemaGeneration || cachedCompletionEngine == nil {
            cachedCompletionEngine = SQLCompletionEngine(schema: schema, engine: engine, syntax: syntax)
            cachedEngineGeneration = schemaGeneration
        }
        return cachedCompletionEngine!
    }
    @ObservationIgnored private var cachedCompletionEngine: SQLCompletionEngine?
    @ObservationIgnored private var cachedEngineGeneration = -1
    /// The host/port a client should actually connect to — the SSH tunnel's local
    /// endpoint when tunnelled, otherwise the direct host. Used by dump/export.
    private(set) var endpoint: NetworkEndpoint?
    /// The database name of the live connection, for dump/export.
    private(set) var database: String?
    /// Databases available on the server, for the schema sidebar's switcher.
    private(set) var databases: [String] = []
    /// Overrides `profile.database` on the next open, so switching database (and any
    /// later auto-reconnect) targets the chosen one rather than the profile default.
    var preferredDatabase: String?

    private(set) var driver: (any DatabaseDriver)?
    private var tunnel: SSHTunnel?
    /// Bumped by every open and close. Introspection started against one connection
    /// compares it before writing back, so a `fetchSchema()` that only lands after a
    /// disconnect or a database switch can't stamp the previous connection's tree
    /// onto the new one.
    private var connectionEpoch = 0
    /// Tells one connection of the session from the next.
    var generation: Int { connectionEpoch }
    /// Last time a query actually ran against this session — the auto-disconnect
    /// idle sweep compares against this, not against when a tab merely sits open.
    private(set) var lastActivityAt = Date()
    /// Connections being torn down right now; the sidebar dot shows a spinner meanwhile.
    private var closing = 0
    var isDisconnecting: Bool { closing > 0 && status == .idle }
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var consoles: [UUID: any DatabaseDriver] = [:]
    /// How this server reads literals (`sql_mode` and the like), known once connected.
    private var syntax: SQLSyntax?
    /// Which database the connection last led to. A result remembers the one it came
    /// from, so its edits can't be saved into another.
    private(set) var origin: String?
    /// Called with every freshly read schema tree.
    @ObservationIgnored var onSchemaLoaded: ((DatabaseTree) -> Void)?
    /// Diagnostics sink, injected by the console. Errors here are what the status
    /// bar can't show: the raw text plus the settings that produced it.
    @ObservationIgnored var log: ConnectionLog?

    init(profile: ConnectionProfile) {
        self.id = profile.id
        self.name = profile.name
        self.colorName = profile.color
        self.engine = profile.kind
    }

    /// Cap on each connect stage (tunnel, then driver) so a silent network never
    /// leaves the session spinning on "Connecting…" forever.
    static let stageTimeout: Duration = .seconds(15)

    var isReady: Bool { status == .ready }
    var isConnecting: Bool { status == .connecting }
    var errorMessage: String? { if case .failed(let m) = status { return m }; return nil }

    /// Resets the idle-disconnect timer — call whenever the session runs a query.
    func touch() { lastActivityAt = Date() }

    /// The SSH server presented a key contradicting the trusted one on the last
    /// connect — kept structured so the UI can offer "trust the new key".
    private(set) var hostKeyMismatch: SSHHostKeyMismatchError?

    /// Opens the connection, or waits for an attempt already under way: several tabs
    /// can ask for the same one at once.
    func open(profile: ConnectionProfile, secrets: Secrets) async {
        if let opening { return await opening.value }
        let attempt = Task { await connect(profile: profile, secrets: secrets) }
        opening = attempt
        await attempt.value
        if opening == attempt { opening = nil }
    }

    /// Waits until a connection attempt under way has ended, either way.
    func settled() async { await opening?.value }

    private func connect(profile: ConnectionProfile, secrets: Secrets) async {
        tearDown(reason: "Reconnecting")
        connectionEpoch &+= 1
        let epoch = connectionEpoch
        name = profile.name
        colorName = profile.color
        schema = nil
        hostKeyMismatch = nil
        status = .connecting
        var opened: (tunnel: SSHTunnel?, driver: (any DatabaseDriver)?) = (nil, nil)
        do {
            let endpoint: NetworkEndpoint
            if let ssh = profile.ssh {
                let via = ssh.configAlias.map { "alias \($0)" }
                    ?? "\(ssh.username)@\(ssh.host):\(ssh.port)"
                log?.record(profile.name, .tunnel, "Opening tunnel via \(via)",
                            detail: Self.tunnelDetail(ssh, profile: profile))
                let tunnel = SSHTunnel()
                opened.tunnel = tunnel
                self.tunnel = tunnel   // stored first so a timeout can still tear it down
                endpoint = try await withTimeout(Self.stageTimeout) {
                    // Closes itself when it finds the time is up.
                    try await tunnel.start(
                        ssh: ssh, secrets: secrets,
                        remoteHost: profile.host, remotePort: profile.port)
                }
                log?.record(profile.name, .tunnel,
                            "Tunnel open on \(endpoint.host):\(endpoint.port)")
            } else {
                endpoint = NetworkEndpoint(host: profile.host, port: profile.port)
            }
            guard epoch == connectionEpoch else { throw CancellationError() }
            self.endpoint = endpoint

            // Reconnect to the chosen database when the user switched away from the
            // profile default (Postgres can't change database on a live connection).
            var target = profile
            if let preferred = preferredDatabase, !preferred.isEmpty { target.database = preferred }
            self.database = target.database
            let effective = target

            let driver: any DatabaseDriver = switch profile.kind {
            case .postgres: PostgresDriver()
            case .mysql, .mariadb: MySQLDriver()   // same wire protocol
            case .sqlite: SQLiteDriver()
            case .redis: RedisDriver()
            }
            opened.driver = driver
            self.driver = driver

            log?.record(profile.name, .connect,
                        profile.kind.isFileBased
                            ? "Opening \(effective.database)"
                            : "Connecting to \(endpoint.host):\(endpoint.port)/\(effective.database)",
                        detail: Self.connectDetail(effective, endpoint: endpoint, secrets: secrets))
            try await withTimeout(Self.stageTimeout) {
                try await driver.connect(profile: effective, secrets: secrets, endpoint: endpoint)
                if Task.isCancelled { await driver.close() }   // too late, nobody is waiting
            }
            guard epoch == connectionEpoch else { throw CancellationError() }
            syntax = await driver.syntax()
            origin = [profile.kind.rawValue, profile.ssh?.host ?? "", profile.host, String(profile.port),
                      effective.database].joined(separator: "|")
            status = .ready
            lastActivityAt = Date()
            serverVersion = try? await driver.serverVersion()
            log?.record(profile.name, .connect,
                        "Connected\(serverVersion.map { " — \($0)" } ?? "")")
            await refreshSchema()
            let available = await fetchDatabases()
            guard epoch == connectionEpoch else { return }
            databases = available
        } catch {
            // A close that landed meanwhile owns the session now, and may have missed
            // what this attempt opened after it.
            guard epoch == connectionEpoch else {
                await opened.driver?.close()
                await opened.tunnel?.stop()
                return
            }
            if let mismatch = error as? SSHHostKeyMismatchError { hostKeyMismatch = mismatch }
            let endpoint = self.endpoint
            // Half a connection is no use: without this the tunnel outlives the failure.
            let doomed = opened
            driver = nil
            tunnel = nil
            self.endpoint = nil
            Task {
                await doomed.driver?.close()
                await doomed.tunnel?.stop()
            }
            status = .failed(Self.message(for: error))
            // The status bar gets one line; the log gets everything.
            log?.record(profile.name, .connect, Self.message(for: error), isError: true,
                        detail: Self.failureDetail(error, profile: profile, endpoint: endpoint))
        }
    }

    /// Tears the connection down (consoles, driver, tunnel) and marks it idle. Logs
    /// only when there was actually something live — connecting also calls this to clear
    /// any prior state, and a fresh first connect has nothing to tear down yet.
    ///
    /// The session is idle, and free to be opened again, before the first `await`: what
    /// takes time is only saying goodbye to connections it no longer owns.
    func close(reason: String = "Disconnected") async {
        opening = nil
        await tearDown(reason: reason)?.value
    }

    @discardableResult
    private func tearDown(reason: String) -> Task<Void, Never>? {
        guard driver != nil || tunnel != nil else { return nil }
        let doomed = (consoles: Array(consoles.values), driver: driver, tunnel: tunnel)
        consoles = [:]
        transactions = [:]
        driver = nil
        tunnel = nil
        serverVersion = nil
        syntax = nil
        schema = nil
        endpoint = nil
        database = nil
        databases = []
        status = .idle
        connectionEpoch &+= 1
        closing += 1
        log?.record(name, .disconnect, reason)
        return Task {
            for console in doomed.consoles { await console.close() }
            await doomed.driver?.close()
            await doomed.tunnel?.stop()
            closing -= 1
        }
    }

    // MARK: Consoles

    /// The connection a console tab has to itself, opened on its first run. Its
    /// transaction, temporary tables and `SET`s are then its own and nobody else's.
    func consoleDriver(for tabID: UUID) async throws -> any DatabaseDriver {
        if let console = consoles[tabID] { return console }
        guard let driver else { throw DatabaseError.notConnected }
        let epoch = connectionEpoch
        let console = try await withTimeout(Self.stageTimeout) {
            let console = try await driver.dedicatedSession(readOnly: false)
            // Too late: nobody is waiting for it any more, so nobody would close it.
            guard !Task.isCancelled else {
                await console.close()
                throw CancellationError()
            }
            return console
        }
        guard epoch == connectionEpoch, consoles[tabID] == nil else {
            await console.close()
            guard let existing = consoles[tabID] else { throw DatabaseError.notConnected }
            return existing
        }
        consoles[tabID] = console
        return console
    }

    /// Where a console tab stands with its transaction, as of its last statement.
    private(set) var transactions: [UUID: TransactionState] = [:]

    func refreshTransaction(for tabID: UUID) async {
        guard let console = consoles[tabID] else { return }
        let state = await console.transactionState()
        guard consoles[tabID] != nil else { return }
        transactions[tabID] = state == .none ? nil : state
    }

    /// Whether disconnecting would lose somebody's transaction, temporary tables or
    /// `SET`s.
    func holdsState() async -> Bool {
        for console in consoles.values where await console.holdsState() { return true }
        return false
    }

    /// Closes a tab's connection; the server rolls back what wasn't committed.
    func closeConsole(for tabID: UUID) {
        guard let console = consoles.removeValue(forKey: tabID) else { return }
        transactions[tabID] = nil
        Task { await console.close() }
    }

    /// Re-introspects the schema of a live connection. A failed read keeps the tree
    /// there was: a stale one still beats none.
    func refreshSchema() async {
        guard let driver else { return }
        let epoch = connectionEpoch
        do {
            let tree = try await driver.fetchSchema()
            // Disconnected or switched database mid-fetch: dropping the result keeps the
            // old database's tree from reappearing under the new connection.
            guard epoch == connectionEpoch else { return }
            schema = tree
            onSchemaLoaded?(tree)
        } catch {
            guard epoch == connectionEpoch else { return }
            log?.record(name, .introspect, "Could not read the schema", isError: true,
                        detail: Self.message(for: error))
        }
    }

    /// Lists the databases on the server (excluding templates/system schemas).
    private func fetchDatabases() async -> [String] {
        guard let driver, let sql = engine.dialect.listDatabasesSQL else { return [] }
        guard let result = try? await driver.execute(sql, maxRows: nil) else { return [] }
        return result.rows.compactMap { $0.first?.text }
    }

    /// Marks the session failed without connecting (e.g. Keychain access denied).
    func reportFailure(_ message: String) {
        status = .failed(message)
        log?.record(name, .connect, message, isError: true)
    }

    // MARK: Diagnostics detail

    private static func tunnelDetail(_ ssh: SSHConfig, profile: ConnectionProfile) -> String {
        var lines = ["SSH host: \(ssh.host):\(ssh.port)", "SSH user: \(ssh.username)"]
        if let alias = ssh.configAlias {
            lines.append("Config alias: \(alias)")
            let blocks = SSHConfigFile.loadDefault()
            let jumps = SSHConfigFile.jumps(to: SSHConfigFile.resolve(alias, in: blocks), in: blocks)
            if !jumps.isEmpty { lines.append("Through: \(jumps.map(\.hostName).joined(separator: ", "))") }
        }
        switch ssh.authMethod {
        case .password: lines.append("Auth: password")
        case .privateKey(let path): lines.append("Auth: key \(path.isEmpty ? "(from ssh config)" : path)")
        }
        lines.append("Forwarding to: \(profile.host):\(profile.port)")
        return lines.joined(separator: "\n")
    }

    private static func connectDetail(_ profile: ConnectionProfile,
                                      endpoint: NetworkEndpoint, secrets: Secrets) -> String {
        [
            "Engine: \(profile.kind.displayName)",
            "Endpoint: \(endpoint.host):\(endpoint.port)",
            "Database: \(profile.database)",
            "User: \(profile.username)",
            "TLS: \(profile.tlsMode.rawValue)",
            "Password: \((secrets.databasePassword?.isEmpty == false) ? "supplied" : "none")",
        ].joined(separator: "\n")
    }

    /// The raw error as well as the message — `DatabaseError` hides the underlying
    /// driver text, which is usually the part that says what actually went wrong.
    private static func failureDetail(_ error: Error, profile: ConnectionProfile,
                                      endpoint: NetworkEndpoint?) -> String {
        var lines = ["Raw error: \(String(reflecting: error))"]
        if let endpoint { lines.append("Endpoint: \(endpoint.host):\(endpoint.port)") }
        lines.append("Engine: \(profile.kind.displayName)")
        lines.append("Database: \(profile.database)")
        lines.append("User: \(profile.username)")
        lines.append("TLS: \(profile.tlsMode.rawValue)")
        if profile.ssh != nil { lines.append("Via SSH tunnel: yes") }
        return lines.joined(separator: "\n")
    }

    /// The engine's dialect as this server speaks it.
    var dialect: any SQLDialect { engine.dialect(syntax: syntax) }
    var pipeline: any ConsolePipeline { engine.consolePipeline(syntax: syntax) }

    /// Quotes an identifier for this engine so mixed-case / reserved names work.
    func quote(_ identifier: String) -> String {
        dialect.quote(identifier)
    }

    static func message(for error: Error) -> String {
        if error is OperationTimeout {
            return String(localized: "Timed out while connecting. Use “Test connection” in the connection’s settings to see whether the tunnel or the database is at fault.")
        }
        if let mismatch = error as? SSHHostKeyMismatchError {
            return String(localized: "SSH host key for \(mismatch.host) changed — possible man-in-the-middle attack. Expected \(mismatch.expectedFingerprint), got \(mismatch.presentedFingerprint).")
        }
        if let unavailable = error as? ConnectionUnavailable { return unavailable.message }
        if error is CancellationError { return String(localized: "Cancelled") }
        guard let dbError = error as? DatabaseError else { return String(describing: error) }
        switch dbError {
        case .notConnected: return String(localized: "Not connected")
        case .connectionFailed(let m): return String(localized: "Connection failed: \(m)")
        case .queryFailed(let m): return m
        case .cancelled: return String(localized: "Cancelled")
        case .unsupported(let m): return String(localized: "Unsupported: \(m)")
        case .sessionLost:
            return String(localized: "The connection was lost, and with it this console’s open transaction or settings (temporary tables, SET). Uncommitted changes were rolled back. Run again to continue on a new connection.")
        case .tooManyRows(let expected, let actual, let statement):
            return String(localized: "Nothing was saved. A change would have touched \(actual) rows instead of \(expected), because the table has rows that can’t be told apart.")
                + "\n\n" + statement
        }
    }
}
