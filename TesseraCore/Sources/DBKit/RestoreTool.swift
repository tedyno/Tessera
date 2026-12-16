import Foundation

/// How to feed a dump back into a database.
public enum RestoreInput: Sendable, Equatable {
    /// Plain `.sql` text, fed to psql / mysql.
    case plainSQL
    /// Gzipped `.sql.gz`; decompressed on the fly and piped in.
    case gzippedSQL
    /// pg_dump's custom format (`.dump`), restored with pg_restore.
    case pgCustom

    /// Guesses the input kind from a file name.
    public static func detect(fileName: String) -> RestoreInput {
        let lower = fileName.lowercased()
        if lower.hasSuffix(".dump") || lower.hasSuffix(".backup") { return .pgCustom }
        if lower.hasSuffix(".gz") { return .gzippedSQL }
        return .plainSQL
    }

    /// The same from what the file starts with, which a name like `backup.dump` or
    /// `shop.backup` says nothing certain about.
    public static func detect(fileName: String, header: Data) -> RestoreInput {
        if header.starts(with: Data("PGDMP".utf8)) { return .pgCustom }
        if header.starts(with: [0x1F, 0x8B]) { return .gzippedSQL }
        return header.isEmpty ? detect(fileName: fileName) : .plainSQL
    }

    public static func detect(file url: URL) -> RestoreInput {
        let handle = try? FileHandle(forReadingFrom: url)
        defer { try? handle?.close() }
        return detect(fileName: url.lastPathComponent, header: (try? handle?.read(upToCount: 8)) ?? Data())
    }

    /// True when the tool reads the dump from stdin rather than opening it itself.
    public var readsStandardInput: Bool { self == .gzippedSQL }
}

public struct RestoreOptions: Sendable, Equatable {
    /// Abort on the first failing statement (psql `ON_ERROR_STOP`).
    public var stopOnError: Bool
    /// Wrap the whole import in one transaction, so a failure leaves nothing behind.
    public var singleTransaction: Bool
    /// pg_restore only: drop objects before recreating them.
    public var dropBeforeCreate: Bool

    public init(stopOnError: Bool = true, singleTransaction: Bool = true,
                dropBeforeCreate: Bool = false) {
        self.stopOnError = stopOnError
        self.singleTransaction = singleTransaction
        self.dropBeforeCreate = dropBeforeCreate
    }
}

/// Builds command lines for restoring a dump (`psql`, `pg_restore`, `mysql`).
/// Pure and unit-tested; the app layer spawns the process.
public enum RestoreTool {
    public static func binaryName(for engine: DatabaseKind, input: RestoreInput) -> String {
        switch engine {
        case .postgres: input == .pgCustom ? "pg_restore" : "psql"
        case .mysql: "mysql"
        case .mariadb: "mariadb"
        case .sqlite: "sqlite3"   // unreachable via the UI; kept total for safety
        case .redis: "redis-cli"   // unreachable: restore is SQL-only
        }
    }

    public static func installHint(for engine: DatabaseKind) -> String {
        switch engine {
        case .postgres:
            """
            Install psql / pg_restore — in Terminal, run:
              brew install libpq && brew link --force libpq
            Then Browse to it (or paste the path):
              /opt/homebrew/opt/libpq/bin/psql   (Apple Silicon)
              /usr/local/opt/libpq/bin/psql      (Intel)
            """
        case .mysql:
            """
            Install the mysql client — in Terminal, run:
              brew install mysql-client && brew link --force mysql-client
            Then Browse to it (or paste the path):
              /opt/homebrew/opt/mysql-client/bin/mysql   (Apple Silicon)
              /usr/local/opt/mysql-client/bin/mysql      (Intel)
            """
        case .mariadb:
            """
            Install the mariadb client — in Terminal, run:
              brew install mariadb
            Then Browse to it (or paste the path):
              /opt/homebrew/bin/mariadb   (Apple Silicon)
              /usr/local/bin/mariadb      (Intel)
            The mysql client from mysql-client works as well.
            """
        case .sqlite:
            "SQLite databases are single files — no restore tool is needed."
        case .redis:
            "Redis connections have no SQL restore tool."
        }
    }

    /// Password goes through the environment, never argv.
    public static func environment(client: DumpClient, connection: DumpConnection) -> [String: String] {
        DumpTool.environment(client: client, connection: connection)
    }

    /// Arguments for the restore. When `input.readsStandardInput` the dump arrives on
    /// stdin, so no file argument is emitted.
    public static func arguments(client: DumpClient, connection: DumpConnection, input: RestoreInput,
                                 filePath: String, options: RestoreOptions) -> [String] {
        switch client {
        case .postgres:
            input == .pgCustom
                ? pgRestoreArguments(connection, filePath: filePath, options: options)
                : psqlArguments(connection, input: input, filePath: filePath, options: options)
        case .mysql, .mariadb:
            // Binary mode keeps the client from rewriting line ends inside values and from
            // obeying commands like `system` in the file.
            DumpTool.mysqlConnectionArguments(client, connection) + ["--binary-mode", connection.database]
        }
    }

    private static func psqlArguments(_ connection: DumpConnection, input: RestoreInput, filePath: String,
                                      options: RestoreOptions) -> [String] {
        // The user's `.psqlrc` is for their terminal; `AUTOCOMMIT off` in it would throw
        // the whole import away.
        var args = DumpTool.postgresConnectionArguments(connection)
            + ["--dbname=\(connection.database)", "--no-psqlrc"]
        // In one transaction the first error undoes everything, but psql would carry on,
        // roll back at the end and still report success.
        if options.stopOnError || options.singleTransaction { args.append(contentsOf: ["-v", "ON_ERROR_STOP=1"]) }
        if options.singleTransaction { args.append("--single-transaction") }
        // Gzipped input is piped in on stdin; plain files psql opens itself.
        if !input.readsStandardInput { args.append(contentsOf: ["-f", filePath]) }
        return args
    }

    private static func pgRestoreArguments(_ connection: DumpConnection, filePath: String,
                                           options: RestoreOptions) -> [String] {
        var args = DumpTool.postgresConnectionArguments(connection)
            + ["--dbname=\(connection.database)", "--no-owner"]
        if options.stopOnError { args.append("--exit-on-error") }
        if options.dropBeforeCreate { args.append(contentsOf: ["--clean", "--if-exists"]) }
        if options.singleTransaction { args.append("--single-transaction") }
        args.append(filePath)
        return args
    }
}
