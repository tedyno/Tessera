import XCTest
import DBKit
@testable import DBDriverPostgres

/// What a console, a grid edit and an MCP read rely on, against a live server.
final class PostgresSessionTests: XCTestCase {
    private var driver: PostgresDriver!
    private var profile: ConnectionProfile!
    private var secrets = Secrets()

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TESSERA_PG_HOST"], let user = env["TESSERA_PG_USER"], let db = env["TESSERA_PG_DB"] else {
            throw XCTSkip("Set TESSERA_PG_* env vars to run Postgres integration tests")
        }
        profile = ConnectionProfile(name: "test", kind: .postgres, host: host,
                                    port: Int(env["TESSERA_PG_PORT"] ?? "5432") ?? 5432,
                                    database: db, username: user, tlsMode: .disable)
        secrets = Secrets(databasePassword: env["TESSERA_PG_PASSWORD"])
        driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets,
                                 endpoint: NetworkEndpoint(host: profile.host, port: profile.port))
        _ = try await driver.execute("DROP SCHEMA IF EXISTS session_test CASCADE")
        _ = try await driver.execute("CREATE SCHEMA session_test")
        _ = try await driver.execute("CREATE TABLE session_test.probe (id int PRIMARY KEY, name text)")
        _ = try await driver.execute("INSERT INTO session_test.probe VALUES (1, 'a'), (2, 'b')")
    }

    override func tearDown() async throws {
        guard let driver else { return }
        _ = try? await driver.execute("DROP SCHEMA IF EXISTS session_test CASCADE")
        await driver.close()
    }

    private func names(_ driver: any DatabaseDriver) async throws -> [String?] {
        try await driver.execute("SELECT name FROM session_test.probe ORDER BY id", maxRows: nil).rows.map { $0[0].text }
    }

    /// How the server sees a backend: `active`, `idle`, `idle in transaction`…
    private func serverState(pid: String) async throws -> String? {
        try await driver.execute("SELECT state FROM pg_stat_activity WHERE pid = \(pid)").rows.first?.first?.text
    }

    private func pid(_ driver: any DatabaseDriver) async throws -> String {
        try await driver.execute("SELECT pg_backend_pid()", maxRows: nil).rows[0][0].text!
    }

    // MARK: Connecting

    /// A pool alone keeps trying, so a wrong port took until the time-out to show, and
    /// showed as one.
    func testConnectingFailsAtOnceAndSaysWhy() async throws {
        func failure(host: String, port: Int, password: String?) async -> String {
            var secrets = secrets
            secrets.databasePassword = password
            let driver = PostgresDriver()
            do {
                try await driver.connect(profile: profile, secrets: secrets, endpoint: NetworkEndpoint(host: host, port: port))
                await driver.close()
                return "connected"
            } catch DatabaseError.connectionFailed(let message) {
                return message
            } catch {
                return "unexpected: \(error)"
            }
        }
        let start = ContinuousClock.now
        let refused = await failure(host: "127.0.0.1", port: 1, password: nil)
        XCTAssertTrue(refused.hasPrefix("127.0.0.1:1: ") && refused.lowercased().contains("refused"), refused)
        let unknown = await failure(host: "nowhere.invalid", port: 5432, password: nil)
        XCTAssertTrue(unknown.hasPrefix("nowhere.invalid: "), unknown)
        let rejected = await failure(host: profile.host, port: profile.port, password: "wrong")
        XCTAssertTrue(rejected.contains("password authentication failed"), rejected)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    // MARK: Transactions

    /// The tracked state has to be the server's, for every way in and out.
    func testTransactionStateMatchesTheServer() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let pid = try await pid(console)
        let steps: [(sql: String, state: TransactionState, server: String)] = [
            ("SELECT 1", .none, "idle"),
            ("BEGIN", .open, "idle in transaction"),
            ("UPDATE session_test.probe SET name = 'x'", .open, "idle in transaction"),
            ("SAVEPOINT s", .open, "idle in transaction"),
            ("SELECT 1/0", .failed, "idle in transaction (aborted)"),
            ("ROLLBACK TO SAVEPOINT s", .open, "idle in transaction"),
            ("COMMIT AND CHAIN", .open, "idle in transaction"),
            ("SELECT nonsense", .failed, "idle in transaction (aborted)"),
            ("COMMIT", .none, "idle"),
            ("START TRANSACTION READ ONLY", .open, "idle in transaction"),
            ("END", .none, "idle"),
            ("SELECT nonsense", .none, "idle"),
        ]
        for step in steps {
            _ = try? await console.execute(step.sql, maxRows: 10)
            let state = await console.transactionState()
            let server = try await serverState(pid: pid)
            XCTAssertEqual(state, step.state, step.sql)
            XCTAssertEqual(server, step.server, step.sql)
        }
        await console.close()
    }

    func testTransactionBelongsToItsOwnSession() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await console.execute("BEGIN", maxRows: nil)
        _ = try await console.execute("UPDATE session_test.probe SET name = 'mine' WHERE id = 1", maxRows: nil)
        _ = try await console.execute("CREATE TEMP TABLE scratch AS SELECT 7 AS n", maxRows: nil)
        let outside = try await names(driver)
        XCTAssertEqual(outside, ["a", "b"])
        let scratch = try await console.execute("SELECT n FROM scratch", maxRows: nil)
        XCTAssertEqual(scratch.rows, [[Cell("7")]])
        _ = try await console.execute("ROLLBACK", maxRows: nil)
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    func testEditInsideTheUsersTransactionStaysTheirs() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await console.execute("BEGIN", maxRows: nil)
        _ = try await console.execute("UPDATE session_test.probe SET name = 'first' WHERE id = 1", maxRows: nil)
        let counts = try await console.executeTransaction([
            TransactionStep(sql: "UPDATE session_test.probe SET name = 'second' WHERE id = 2", expectedRows: 1)])
        XCTAssertEqual(counts, [1])
        do {
            try await console.executeTransaction([TransactionStep(sql: "DELETE FROM session_test.probe", expectedRows: 1)])
            XCTFail("expected a refusal")
        } catch DatabaseError.tooManyRows {}
        do {
            try await console.executeTransaction([TransactionStep(sql: "INSERT INTO session_test.probe VALUES (1)")])
            XCTFail("expected a duplicate key")
        } catch DatabaseError.queryFailed {}
        let state = await console.transactionState()
        XCTAssertEqual(state, .open)
        let inside = try await names(console)
        XCTAssertEqual(inside, ["first", "second"])
        let outside = try await names(driver)
        XCTAssertEqual(outside, ["a", "b"])
        await console.close()
    }

    func testEditsAreAllOrNothing() async throws {
        do {
            try await driver.executeTransaction([
                TransactionStep(sql: "UPDATE session_test.probe SET name = 'x' WHERE id = 1", expectedRows: 1),
                TransactionStep(sql: "INSERT INTO session_test.probe VALUES (2, 'c')", expectedRows: 1)])
            XCTFail("expected a duplicate key")
        } catch DatabaseError.queryFailed {}
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
    }

    // MARK: Read only

    func testReadOnlySessionCannotWrite() async throws {
        _ = try await driver.execute("""
            CREATE FUNCTION session_test.wipe() RETURNS int LANGUAGE sql AS $$ DELETE FROM session_test.probe RETURNING id $$
            """)
        let session = try await driver.dedicatedSession(readOnly: true)
        let read = try await names(session)
        XCTAssertEqual(read, ["a", "b"])
        for sql in ["SELECT session_test.wipe()", "DELETE FROM session_test.probe",
                    "WITH d AS (DELETE FROM session_test.probe RETURNING id) SELECT * FROM d"] {
            do {
                _ = try await session.execute(sql, maxRows: 100)
                XCTFail("expected a refusal: \(sql)")
            } catch DatabaseError.queryFailed(let message) {
                XCTAssertTrue(message.contains("read-only"), message)
            }
        }
        let after = try await names(session)
        XCTAssertEqual(after, ["a", "b"])
        await session.close()
    }

    // MARK: Row cap

    func testRowCapStopsTheServer() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let pid = try await pid(console)
        let start = ContinuousClock.now
        let result = try await console.execute("SELECT generate_series(1, 200000000) AS n, 'x'", maxRows: 10)
        XCTAssertEqual(result.rows.count, 10)
        XCTAssertTrue(result.isTruncated)
        var server = try await serverState(pid: pid)
        XCTAssertEqual(server, "idle")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))

        // In a transaction a cancel would fail it.
        _ = try await console.execute("BEGIN", maxRows: nil)
        let inside = try await console.execute("SELECT generate_series(1, 200000000) AS n;", maxRows: 10)
        XCTAssertEqual(inside.rows.count, 10)
        XCTAssertEqual(inside.columns.map(\.name), ["n"])
        XCTAssertTrue(inside.isTruncated)
        server = try await serverState(pid: pid)
        XCTAssertEqual(server, "idle in transaction")
        let exact = try await console.execute("SELECT * FROM session_test.probe", maxRows: 2)
        XCTAssertFalse(exact.isTruncated)
        _ = try await console.execute("COMMIT", maxRows: nil)
        await console.close()
    }

    /// A truncated statement with an effect has to run to its end.
    func testRowCapDoesNotCutAWriteShort() async throws {
        _ = try await driver.execute("CREATE SEQUENCE session_test.seq")
        let result = try await driver.execute(
            "INSERT INTO session_test.probe SELECT n, 'new' FROM generate_series(10, 5009) n RETURNING id", maxRows: 3)
        XCTAssertEqual(result.rows.count, 3)
        XCTAssertTrue(result.isTruncated)
        let count = try await driver.execute("SELECT count(*) FROM session_test.probe")
        XCTAssertEqual(count.rows[0][0].text, "5002")
        _ = try await driver.execute("SELECT nextval('session_test.seq') FROM generate_series(1, 5000)", maxRows: 3)
        let last = try await driver.execute("SELECT last_value FROM session_test.seq")
        XCTAssertEqual(last.rows[0][0].text, "5000")
    }

    // MARK: Losing and stopping

    func testCancelReportsACancellationNotPartialRows() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let running = Task {
            try await console.execute("SELECT n, pg_sleep(0.01) FROM generate_series(1, 100000) n", maxRows: nil)
        }
        try await Task.sleep(for: .milliseconds(500))
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("expected a cancellation")
        } catch DatabaseError.cancelled {}

        // Cancelling only the Swift task used to pass off the rows read so far as all.
        let abandoned = Task { try await console.execute("SELECT generate_series(1, 200000000)", maxRows: nil) }
        try await Task.sleep(for: .milliseconds(200))
        let start = ContinuousClock.now
        abandoned.cancel()
        do {
            _ = try await abandoned.value
            XCTFail("expected a cancellation")
        } catch DatabaseError.cancelled {}
        let after = try await names(console)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    /// The pool serves several tabs; stopping one must not stop another.
    func testCancelStopsOnlyItsOwnQuery() async throws {
        let driver = driver!
        let start = ContinuousClock.now
        let doomed = Task { try await driver.execute("SELECT pg_sleep(20)") }
        let other = Task { try await driver.execute("SELECT 'done' FROM pg_sleep(1)") }
        try await Task.sleep(for: .milliseconds(300))
        doomed.cancel()
        do {
            _ = try await doomed.value
            XCTFail("expected a cancellation")
        } catch DatabaseError.cancelled {}
        let result = try await other.value
        XCTAssertEqual(result.rows, [[Cell("done")]])
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testCancelledEditIsRolledBack() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let saving = Task {
            try await console.executeTransaction([
                TransactionStep(sql: "UPDATE session_test.probe SET name = 'x'"),
                TransactionStep(sql: "DO $$ BEGIN PERFORM pg_sleep(20); END $$")])
        }
        try await Task.sleep(for: .milliseconds(300))
        saving.cancel()
        _ = try? await saving.value
        let state = await console.transactionState()
        XCTAssertEqual(state, .none)
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    func testDroppedConnectionIsReopenedUnlessItHeldState() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await driver.execute("SELECT pg_terminate_backend(\(try await pid(console)))")
        try await Task.sleep(for: .milliseconds(200))
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])

        _ = try await console.execute("BEGIN", maxRows: nil)
        _ = try await driver.execute("SELECT pg_terminate_backend(\(try await pid(console)))")
        try await Task.sleep(for: .milliseconds(200))
        do {
            _ = try await console.execute("SELECT 1", maxRows: nil)
            XCTFail("the lost transaction must be reported")
        } catch DatabaseError.sessionLost {}
        let again = try await names(console)
        XCTAssertEqual(again, ["a", "b"])
        await console.close()
    }

    func testCloseEndsARunningQuery() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let pid = try await pid(console)
        let running = Task { try await console.execute("SELECT pg_sleep(30)", maxRows: nil) }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        await console.close()
        _ = try? await running.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        try await Task.sleep(for: .milliseconds(500))
        let state = try await serverState(pid: pid)
        XCTAssertNil(state, "the backend must not be left running")
    }

    // MARK: Schema

    func testForeignKeysAcrossSchemasAndSharedNames() async throws {
        for sql in [
            "CREATE TABLE session_test.parent_a (id int PRIMARY KEY)",
            "CREATE TABLE session_test.parent_b (code int PRIMARY KEY)",
            "CREATE TABLE session_test.child_a (ref int, CONSTRAINT fk_parent FOREIGN KEY (ref) REFERENCES session_test.parent_a)",
            "CREATE TABLE session_test.child_b (ref int, CONSTRAINT fk_parent FOREIGN KEY (ref) REFERENCES session_test.parent_b)",
            "CREATE TABLE session_test.elsewhere (customer int REFERENCES public.customers (id))",
            "CREATE TABLE session_test.pair (a int, b int, PRIMARY KEY (a, b))",
            "CREATE TABLE session_test.pair_child (x int, y int, FOREIGN KEY (x, y) REFERENCES session_test.pair (a, b))",
        ] { _ = try await driver.execute(sql) }
        let tables = try await schemaTables()
        XCTAssertEqual(tables["child_a"]?.columns[0].references,
                       ForeignKeyTarget(schema: "session_test", table: "parent_a", column: "id"))
        XCTAssertEqual(tables["child_b"]?.columns[0].references,
                       ForeignKeyTarget(schema: "session_test", table: "parent_b", column: "code"))
        XCTAssertEqual(tables["elsewhere"]?.columns[0].references,
                       ForeignKeyTarget(schema: "public", table: "customers", column: "id"))
        XCTAssertEqual(tables["pair_child"]?.columns.map(\.isForeignKey), [true, true])
        XCTAssertEqual(tables["pair_child"]?.columns.compactMap(\.references), [],
                       "one half of a composite key would point at the wrong rows")
    }

    func testColumnsIndexesAndMaterializedViews() async throws {
        for sql in [
            """
            CREATE TABLE session_test.shapes (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, old serial,
                tags text[] NOT NULL, "Mixed ""Case" varchar(20), email text)
            """,
            """
            CREATE UNIQUE INDEX by_email ON session_test.shapes (lower(email), "Mixed ""Case" DESC) INCLUDE (old) WHERE old > 1
            """,
            "CREATE MATERIALIZED VIEW session_test.snapshot AS SELECT id FROM session_test.shapes",
        ] { _ = try await driver.execute(sql) }
        let tables = try await schemaTables()
        let shapes = try XCTUnwrap(tables["shapes"])
        XCTAssertEqual(shapes.columns.map(\.isAutoIncrement), [true, true, false, false, false])
        XCTAssertEqual(shapes.columns.map(\.isNullable), [false, false, false, true, true])
        XCTAssertEqual(shapes.columns[2].dataType, "text[]")
        XCTAssertEqual(shapes.columns[3].name, "Mixed \"Case")
        XCTAssertEqual(shapes.indexes.first { $0.name == "by_email" },
                       SchemaIndex(name: "by_email", columns: ["lower(email)", "Mixed \"Case"], isUnique: true))
        XCTAssertEqual(tables["snapshot"]?.kind, .view)
        XCTAssertEqual(tables["snapshot"]?.columns.map(\.name), ["id"])
        let result = try await driver.execute("SELECT * FROM session_test.shapes")
        XCTAssertEqual(result.columns.first?.origin, shapes.serverID.map(ColumnOrigin.id))
    }

    /// What the change-type sheet starts from; a bare `numeric` there would drop the scale.
    func testColumnTypeQueryKeepsLengthAndPrecision() async throws {
        _ = try await driver.execute("""
            CREATE TABLE session_test."Odd ""T'able" ("it's" numeric(10,2), name varchar(20), tags text[], at timestamptz(3))
            """)
        for (column, type) in ["it's": "numeric(10,2)", "name": "character varying(20)",
                               "tags": "text[]", "at": "timestamp(3) with time zone"] {
            let query = SchemaDDL.columnTypeQuery(column, table: "Odd \"T'able", schema: "session_test")
            let found = try await driver.execute(query)
            XCTAssertEqual(found.rows.first?.first?.text, type, column)
        }
        let missing = try await driver.execute(SchemaDDL.columnTypeQuery("gone", table: "probe", schema: "session_test"))
        XCTAssertTrue(missing.rows.isEmpty)
    }

    // MARK: Dump and restore

    func testDumpRoundTripKeepsAwkwardTables() async throws {
        let runner = DumpRunner()
        guard let dump = await runner.locateBest(kind: .postgres, serverMajor: 18, override: nil),
              let psql = await runner.locateBest(named: "psql", engine: .postgres, serverMajor: 18, override: nil),
              let restore = await runner.locateBest(named: "pg_restore", engine: .postgres, serverMajor: 18, override: nil) else {
            throw XCTSkip("The Postgres client tools are not installed")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pg-dump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let connection = DumpConnection(host: profile.host, port: profile.port, user: profile.username,
                                        database: profile.database, password: secrets.databasePassword, tls: .disable)
        _ = try await driver.execute(#"CREATE TABLE session_test."Orders.v1" (id int PRIMARY KEY, path text)"#)
        _ = try await driver.execute(#"INSERT INTO session_test."Orders.v1" VALUES (1, E'C:\\new\r\n''x''')"#)
        func path() async throws -> [String?] {
            try await driver.execute(#"SELECT path FROM session_test."Orders.v1" ORDER BY id"#).rows.map { $0[0].text }
        }
        let expected = try await path()

        for (name, options, tool) in [("a.sql", DumpOptions(), psql), ("a.sql.gz", DumpOptions(gzip: true), psql),
                                      ("a.dump", DumpOptions(format: .custom), restore)] {
            var options = options
            options.schemas = ["session_test"]
            options.tables = ["session_test.Orders.v1"]
            let file = folder.appendingPathComponent(name)
            let dumped = await runner.dump(engine: .postgres, binaryPath: dump, connection: connection, options: options, to: file)
            XCTAssertEqual(dumped, .succeeded, name)

            // Into a table that is there: an error, and nothing changed.
            let refused = await runner.restore(engine: .postgres, binaryPath: tool, connection: connection,
                                               input: .detect(file: file), from: file,
                                               options: RestoreOptions(stopOnError: false))
            guard case .failed(.tool) = refused else { return XCTFail("\(name): \(refused)") }
            _ = try await driver.execute(#"DROP TABLE session_test."Orders.v1""#)
            let restored = await runner.restore(engine: .postgres, binaryPath: tool, connection: connection,
                                                input: .detect(file: file), from: file, options: RestoreOptions())
            XCTAssertEqual(restored, .succeeded, name)
            let after = try await path()
            XCTAssertEqual(after, expected, name)
        }
    }

    /// `information_schema` hides keys from a role that may only read.
    func testReadingRoleSeesKeys() async throws {
        _ = try? await driver.execute("DROP OWNED BY session_reader")
        _ = try? await driver.execute("DROP ROLE IF EXISTS session_reader")
        _ = try await driver.execute("CREATE ROLE session_reader LOGIN PASSWORD 'throwaway'")
        _ = try await driver.execute("GRANT USAGE ON SCHEMA session_test TO session_reader")
        _ = try await driver.execute("GRANT SELECT ON session_test.probe TO session_reader")
        var readerProfile = profile!
        readerProfile.username = "session_reader"
        let reader = PostgresDriver()
        try await reader.connect(profile: readerProfile, secrets: Secrets(databasePassword: "throwaway"),
                                 endpoint: NetworkEndpoint(host: profile.host, port: profile.port))
        let tree = try await reader.fetchSchema()
        let probe = tree.schemas.first { $0.name == "session_test" }?.tables.first { $0.name == "probe" }
        XCTAssertEqual(probe?.columns.first?.isPrimaryKey, true)
        await reader.close()
        _ = try await driver.execute("DROP OWNED BY session_reader")
        _ = try await driver.execute("DROP ROLE session_reader")
    }

    func testGeneratedColumnsAreLeftToTheServer() async throws {
        let driver = driver!
        _ = try await driver.execute("DROP TABLE IF EXISTS session_test.generated_probe", maxRows: nil)
        _ = try await driver.execute("""
            CREATE TABLE session_test.generated_probe (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, a int,
                                          made timestamptz DEFAULT now(), s int GENERATED ALWAYS AS (a * 3) STORED)
            """, maxRows: nil)
        let table = try await schemaTables()["generated_probe"]
        XCTAssertEqual(table?.columns.map(\.isAutoIncrement), [true, false, false, true])
        _ = try await driver.execute("DROP TABLE session_test.generated_probe", maxRows: nil)
    }

    private func schemaTables() async throws -> [String: SchemaTable] {
        let tree = try await driver.fetchSchema()
        let tables = tree.schemas.first { $0.name == "session_test" }?.tables ?? []
        return Dictionary(uniqueKeysWithValues: tables.map { ($0.name, $0) })
    }
}
