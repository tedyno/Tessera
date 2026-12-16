import Foundation

/// Driver-level errors, independent of any specific engine.
public enum DatabaseError: Error, Sendable, Equatable {
    case notConnected
    case connectionFailed(String)
    case queryFailed(String)
    case cancelled
    case unsupported(String)
    /// The server dropped a connection that held state of its own: an open
    /// transaction, temporary tables, `SET` values. The next statement gets a new one.
    case sessionLost
    /// A grid edit matched more rows than the one it was made on; nothing was written.
    case tooManyRows(expected: Int, actual: Int, statement: String)
}

/// Where a connection stands with respect to transactions.
public enum TransactionState: Sendable, Equatable {
    case none
    case open
    /// A statement failed inside the transaction and the server refuses everything
    /// until a ROLLBACK (Postgres).
    case failed
}

/// One write of an atomic batch. `expectedRows` is how many rows it is meant to touch.
public struct TransactionStep: Sendable, Equatable {
    public var sql: String
    public var expectedRows: Int?

    public init(sql: String, expectedRows: Int? = nil) {
        self.sql = sql
        self.expectedRows = expectedRows
    }
}

/// Uniform contract for a database engine. `DBKit` knows **nothing** about NIO or
/// concrete drivers — implementations (`DBDriverPostgres`, `DBDriverMySQL`) depend
/// on this protocol, not the other way around. The UI layer works purely through it.
///
/// `endpoint` is the actual TCP target: either the profile host directly, or the
/// local end of an SSH tunnel (see `NetworkEndpoint`). The driver knows nothing
/// about SSH.
///
/// Cancelling the task that runs a query stops the query on the server too, and only
/// that one; it then throws `DatabaseError.cancelled`.
public protocol DatabaseDriver: Sendable {
    func connect(profile: ConnectionProfile, secrets: Secrets, endpoint: NetworkEndpoint) async throws
    func fetchSchema() async throws -> DatabaseTree
    /// Runs `sql`, reading at most `maxRows` rows (nil = no cap). Stopping early
    /// keeps a huge result from being pulled entirely into memory; the result is
    /// then marked `isTruncated`.
    func execute(_ sql: String, maxRows: Int?) async throws -> QueryResult
    /// Runs `sql` and streams its rows into `sink` in batches of up to `batchSize`,
    /// so an arbitrarily large result never has to be held in memory at once. The
    /// default implementation falls back to the buffered `execute` (correct, but
    /// not constant-memory); drivers override it to pull rows incrementally.
    func stream(_ sql: String, batchSize: Int, into sink: RowSink) async throws
    /// Runs `steps` atomically on a single connection and returns how many rows each
    /// one touched (nil when the engine doesn't say). Any failure, or a step touching
    /// more rows than expected, undoes all of them. Inside a transaction the user has
    /// open the steps become part of it, for the user to commit.
    @discardableResult
    func executeTransaction(_ steps: [TransactionStep]) async throws -> [Int?]
    /// A connection of its own to the same database, so a transaction, a temporary
    /// table or a `SET` belongs to whoever opened it. With `readOnly` the server
    /// refuses every write on it. The caller closes it.
    func dedicatedSession(readOnly: Bool) async throws -> any DatabaseDriver
    func transactionState() async -> TransactionState
    /// Whether a transaction, a temporary table or a `SET` would be lost with the
    /// connection, so it can't be closed and quietly opened again.
    func holdsState() async -> Bool
    /// The engine's syntax as this server is configured (`sql_mode` and the like),
    /// nil when it has none.
    func syntax() async -> SQLSyntax?
    /// The database server version string (e.g. "16.3").
    func serverVersion() async throws -> String
    func close() async
}

public extension DatabaseDriver {
    func transactionState() async -> TransactionState { .none }
    func holdsState() async -> Bool { await transactionState() != .none }
    func syntax() async -> SQLSyntax? { nil }

    @discardableResult
    func executeTransaction(_ statements: [String]) async throws -> [Int?] {
        try await executeTransaction(statements.map { TransactionStep(sql: $0) })
    }

    /// Convenience for callers that don't need a row cap.
    func execute(_ sql: String) async throws -> QueryResult {
        try await execute(sql, maxRows: nil)
    }

    /// Buffered fallback: fetch the whole result, then feed it to `sink` in
    /// batches. Correct for any driver; overridden where true streaming exists.
    func stream(_ sql: String, batchSize: Int, into sink: RowSink) async throws {
        let result = try await execute(sql, maxRows: nil)
        try sink.begin(columns: result.columns)
        var start = 0
        while start < result.rows.count {
            let end = Swift.min(start + batchSize, result.rows.count)
            try sink.write(Array(result.rows[start..<end]))
            start = end
        }
        try sink.finish()
    }
}
