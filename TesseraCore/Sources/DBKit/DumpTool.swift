import Foundation

/// What and how to dump. `schemas`/`tables` empty means the whole database.
public struct DumpOptions: Sendable, Equatable {
    /// pg_dump output format; MySQL is always plain SQL.
    public enum Format: String, Sendable, Equatable { case plain, custom }

    public var schemas: [String]
    public var tables: [String]
    public var includeStructure: Bool
    public var includeData: Bool
    /// Emit DROP before CREATE (pg `--clean` / mysql `--add-drop-table`).
    public var dropBeforeCreate: Bool
    /// Make the drops `IF EXISTS` (pg `--if-exists`; implicit on MySQL).
    public var dropIfExists: Bool
    /// Include CREATE DATABASE (pg `--create` / mysql `--databases`).
    public var createDatabase: Bool
    /// Portable `INSERT` statements instead of COPY / extended inserts.
    public var useInsertStatements: Bool
    /// pg_dump format (plain SQL, or custom for pg_restore).
    public var format: Format
    /// Pipe the output through gzip (`.gz`). Not used with the custom format.
    public var gzip: Bool
    /// MySQL: include stored routines and events, which its tool leaves out unless told.
    /// Reading them takes privileges an account that only sees tables doesn't have.
    public var includeRoutines: Bool

    public init(schemas: [String] = [], tables: [String] = [],
                includeStructure: Bool = true, includeData: Bool = true,
                dropBeforeCreate: Bool = false, dropIfExists: Bool = false,
                createDatabase: Bool = false, useInsertStatements: Bool = false,
                format: Format = .plain, gzip: Bool = false,
                includeRoutines: Bool = false) {
        self.schemas = schemas
        self.tables = tables
        self.includeStructure = includeStructure
        self.includeData = includeData
        self.dropBeforeCreate = dropBeforeCreate
        self.dropIfExists = dropIfExists
        self.createDatabase = createDatabase
        self.useInsertStatements = useInsertStatements
        self.format = format
        self.gzip = gzip
        self.includeRoutines = includeRoutines
    }
}

/// Where a dump or restore tool connects, and how the connection is protected.
public struct DumpConnection: Sendable, Equatable {
    /// The address to dial: the profile's, or the local end of its SSH tunnel.
    public var host: String
    public var port: Int
    /// The name the server's certificate is issued for, when `host` is a tunnel's end.
    public var serverName: String
    public var user: String
    public var database: String
    public var password: String?
    public var tls: TLSMode

    public init(host: String, port: Int, serverName: String? = nil, user: String, database: String,
                password: String? = nil, tls: TLSMode = .prefer) {
        self.host = host
        self.port = port
        self.serverName = serverName ?? host
        self.user = user
        self.database = database
        self.password = password
        self.tls = tls
    }
}

/// Whose client a binary is. MySQL's and MariaDB's dump each other's servers, but they
/// spell their TLS options differently — and either may be installed as `mysqldump`.
public enum DumpClient: Sendable, Equatable {
    case postgres, mysql, mariadb

    /// `version` is what the binary prints for `--version`.
    public init(engine: DatabaseKind, version: String?) {
        if engine == .postgres { self = .postgres }
        else if let version { self = version.lowercased().contains("mariadb") ? .mariadb : .mysql }
        else { self = engine == .mariadb ? .mariadb : .mysql }
    }
}

/// Builds command lines for the external `pg_dump` / `mysqldump` binaries. Pure and
/// unit-tested; the process is actually spawned by the app layer.
public enum DumpTool {
    /// The binary a given engine dumps with. SQLite has no dump tool here — the
    /// database is a single file and export is disabled for it in the UI.
    public static func binaryName(for kind: DatabaseKind) -> String {
        switch kind {
        case .postgres: "pg_dump"
        case .mysql: "mysqldump"
        case .mariadb: "mariadb-dump"
        case .sqlite: "sqlite3"   // unreachable via the UI; kept total for safety
        case .redis: "redis-cli"   // unreachable: dumps are SQL-only
        }
    }

    /// The major version from a server or `--version` string (e.g. "16.2" → 16,
    /// "8.0.35" → 8). The first integer in the string.
    public static func majorVersion(_ text: String) -> Int? {
        guard let range = text.range(of: #"\d+"#, options: .regularExpression) else { return nil }
        return Int(text[range])
    }

    /// Directories searched for the binary (in order) when no explicit path is set.
    /// Includes the keg-only Homebrew paths for `libpq` / `mysql-client`, which aren't
    /// symlinked into `bin` unless the user runs `brew link`.
    public static let searchDirectories: [String] = [
        "/opt/homebrew/bin",                                            // Homebrew (Apple silicon)
        "/usr/local/bin",                                              // Homebrew (Intel) / manual
        "/opt/homebrew/opt/libpq/bin",                                // keg-only libpq (Apple silicon)
        "/usr/local/opt/libpq/bin",                                   // keg-only libpq (Intel)
        "/opt/homebrew/opt/mysql-client/bin",                         // keg-only mysql-client (Apple silicon)
        "/usr/local/opt/mysql-client/bin",                            // keg-only mysql-client (Intel)
        "/Applications/Postgres.app/Contents/Versions/latest/bin",     // Postgres.app
        "/usr/bin",
    ]

    /// Complete, copy-pasteable install instructions for the missing binary — enough
    /// for anyone to get it working, including the keg-only path to set by hand.
    public static func installHint(for kind: DatabaseKind) -> String {
        switch kind {
        case .postgres:
            """
            Install pg_dump — in Terminal, run:
              brew install libpq && brew link --force libpq
            Then Browse to it (or paste the path):
              /opt/homebrew/opt/libpq/bin/pg_dump   (Apple Silicon)
              /usr/local/opt/libpq/bin/pg_dump      (Intel)
            """
        case .mysql:
            """
            Install mysqldump — in Terminal, run:
              brew install mysql-client && brew link --force mysql-client
            Then Browse to it (or paste the path):
              /opt/homebrew/opt/mysql-client/bin/mysqldump   (Apple Silicon)
              /usr/local/opt/mysql-client/bin/mysqldump      (Intel)
            """
        case .mariadb:
            """
            Install mariadb-dump — in Terminal, run:
              brew install mariadb
            Then Browse to it (or paste the path):
              /opt/homebrew/bin/mariadb-dump   (Apple Silicon)
              /usr/local/bin/mariadb-dump      (Intel)
            mysqldump from mysql-client works as well.
            """
        case .sqlite:
            "SQLite databases are single files — no dump tool is needed."
        case .redis:
            "Redis connections have no SQL dump tool."
        }
    }

    /// Where the dump/restore tool should connect. A tunnelled profile's host is the
    /// address *behind* the tunnel (often 127.0.0.1:3306 on the server), so without a
    /// live tunnel endpoint there is no valid target — nil, never the profile's host,
    /// which would silently hit a database on this Mac instead.
    public static func endpoint(for profile: ConnectionProfile,
                                live: NetworkEndpoint?) -> NetworkEndpoint? {
        if let live { return live }
        guard profile.ssh == nil else { return nil }
        return NetworkEndpoint(host: profile.host, port: profile.port)
    }

    /// Arguments (excluding the binary path); dump content goes to the tool's stdout,
    /// which the caller redirects to the output file.
    public static func arguments(client: DumpClient, connection: DumpConnection, options: DumpOptions) -> [String] {
        switch client {
        case .postgres: postgresArguments(connection, options: options)
        case .mysql, .mariadb: mysqlArguments(client, connection, options: options)
        }
    }

    /// The certificates macOS trusts, in the one form both clients read.
    private static let systemCertificates = "/etc/ssl/cert.pem"

    /// Environment carrying the password (never passed on argv, which is world-readable)
    /// and, for Postgres, what protects the connection.
    public static func environment(client: DumpClient, connection: DumpConnection) -> [String: String] {
        var environment: [String: String] = [:]
        let password = connection.password.flatMap { $0.isEmpty ? nil : $0 }
        switch client {
        case .postgres:
            environment["PGPASSWORD"] = password
            environment["PGSSLMODE"] = connection.tls.rawValue
            if connection.tls == .verifyCA || connection.tls == .verifyFull {
                environment["PGSSLROOTCERT"] = systemCertificates
            }
            // Dial the tunnel, but check the certificate against the server's own name.
            if connection.serverName != connection.host { environment["PGHOSTADDR"] = connection.host }
        case .mysql, .mariadb:
            environment["MYSQL_PWD"] = password   // mariadb clients honour it too
        }
        return environment
    }

    // MARK: - Per-engine argument builders

    static func postgresConnectionArguments(_ connection: DumpConnection) -> [String] {
        ["--host=\(connection.serverName)", "--port=\(connection.port)", "--username=\(connection.user)", "--no-password"]
    }

    /// Whether the tool can check the server the way the connection asks for. Through a
    /// tunnel the MySQL clients would look for 127.0.0.1 in its certificate, and can't be
    /// told otherwise; MariaDB's always looks for the name.
    public static func canVerify(client: DumpClient, connection: DumpConnection) -> Bool {
        guard connection.serverName != connection.host else { return true }
        return switch (client, connection.tls) {
        case (.mysql, .verifyFull), (.mariadb, .verifyFull), (.mariadb, .verifyCA): false
        default: true
        }
    }

    /// Without `--protocol`, a host of `localhost` makes the client ignore the port and
    /// use the local socket — a different server whenever the profile's one runs in a
    /// container.
    static func mysqlConnectionArguments(_ client: DumpClient, _ connection: DumpConnection) -> [String] {
        var args = ["--protocol=TCP", "--host=\(connection.host)", "--port=\(connection.port)",
                    "--user=\(connection.user)", "--default-character-set=utf8mb4"]
        let verifies = connection.tls == .verifyCA || connection.tls == .verifyFull
        if client == .mariadb {
            switch connection.tls {
            case .disable: args.append("--skip-ssl")
            case .prefer: args.append("--skip-ssl-verify-server-cert")
            case .require: args += ["--ssl", "--skip-ssl-verify-server-cert"]
            case .verifyCA, .verifyFull: args += ["--ssl", "--ssl-verify-server-cert"]
            }
        } else {
            let mode = switch connection.tls {
            case .disable: "DISABLED"
            case .prefer: "PREFERRED"
            case .require: "REQUIRED"
            case .verifyCA: "VERIFY_CA"
            case .verifyFull: "VERIFY_IDENTITY"
            }
            args.append("--ssl-mode=\(mode)")
            // MySQL 8's default login needs the server's key when nothing encrypts it.
            if connection.tls == .disable || connection.tls == .prefer { args.append("--loose-get-server-public-key") }
        }
        if verifies { args.append("--ssl-ca=\(systemCertificates)") }
        return args
    }

    /// pg_dump reads names as patterns: it folds them to lower case and splits them at
    /// dots unless quoted, so a table called `Orders` was never found. `*` and `?` keep
    /// their meaning — they are what someone typing into the field wants.
    static func postgresPattern(_ name: String) -> String {
        var result = "", literal = ""
        func flush() {
            if !literal.isEmpty { result += "\"" + literal.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            literal = ""
        }
        for character in name {
            if character == "*" || character == "?" { flush(); result.append(character) } else { literal.append(character) }
        }
        flush()
        return result
    }

    private static func postgresTablePattern(_ table: String, schemas: [String]) -> String {
        for schema in schemas where table.hasPrefix(schema + ".") {
            return postgresPattern(schema) + "." + postgresPattern(String(table.dropFirst(schema.count + 1)))
        }
        if let dot = table.firstIndex(of: ".") {
            return postgresPattern(String(table[..<dot])) + "." + postgresPattern(String(table[table.index(after: dot)...]))
        }
        return (schemas.count == 1 ? postgresPattern(schemas[0]) + "." : "") + postgresPattern(table)
    }

    private static func postgresArguments(_ connection: DumpConnection, options: DumpOptions) -> [String] {
        var args = postgresConnectionArguments(connection) + ["--no-owner"]
        args.append(options.format == .custom ? "--format=custom" : "--format=plain")
        if options.includeStructure && !options.includeData { args.append("--schema-only") }
        if options.includeData && !options.includeStructure { args.append("--data-only") }
        // pg_dump refuses to drop what it isn't also creating.
        if options.dropBeforeCreate, options.includeStructure {
            args.append("--clean")
            if options.dropIfExists { args.append("--if-exists") }
        }
        if options.createDatabase { args.append("--create") }
        if options.useInsertStatements { args.append("--inserts") }
        let schemas = options.schemas.filter { !$0.isEmpty }
        for schema in schemas { args.append("--schema=\(postgresPattern(schema))") }
        for table in options.tables where !table.isEmpty {
            args.append("--table=\(postgresTablePattern(table, schemas: schemas))")
        }
        args.append(connection.database)
        return args
    }

    private static func mysqlArguments(_ client: DumpClient, _ connection: DumpConnection,
                                       options: DumpOptions) -> [String] {
        var args = mysqlConnectionArguments(client, connection)
        // The tool's own default locks every table for as long as the dump takes. One
        // snapshot is as consistent and lets the application keep writing.
        args += ["--single-transaction", "--quick", "--hex-blob"]
        // Both need privileges an application's account doesn't have, and neither belongs
        // in a dump meant for another server.
        args.append("--no-tablespaces")
        if client == .mysql { args.append("--set-gtid-purged=OFF") }
        if options.includeStructure && !options.includeData { args.append("--no-data") }
        if options.includeData && !options.includeStructure { args.append("--no-create-info") }
        // Dropping is the tool's default, so leaving the option out isn't enough.
        args.append(options.dropBeforeCreate ? "--add-drop-table" : "--skip-add-drop-table")
        if options.useInsertStatements { args.append("--complete-insert"); args.append("--skip-extended-insert") }

        // For MySQL a schema is a database; the schemas field is ignored (the database
        // is the scope). Tables restrict within it.
        let tables = options.tables.filter { !$0.isEmpty }
        if tables.isEmpty, options.includeStructure, options.includeRoutines { args += ["--routines", "--events"] }
        if !tables.isEmpty {
            args.append(connection.database)
            args.append(contentsOf: tables)
        } else if options.createDatabase {
            if options.dropBeforeCreate { args.append("--add-drop-database") }
            args.append("--databases")
            args.append(connection.database)
        } else {
            args.append(connection.database)
        }
        return args
    }
}
