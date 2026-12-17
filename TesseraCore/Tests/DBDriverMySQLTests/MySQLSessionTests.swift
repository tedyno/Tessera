import XCTest
import DBKit
@testable import DBDriverMySQL

/// What a console, a grid edit and an MCP read rely on, against a live server. Runs
/// for MySQL and, through the subclass below, for MariaDB.
class MySQLSessionTests: XCTestCase {
    var kind: DatabaseKind { .mysql }
    var prefix: String { "TESSERA_MYSQL" }

    private var driver: MySQLDriver!

    override func setUp() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["\(prefix)_HOST"], let user = env["\(prefix)_USER"], let db = env["\(prefix)_DB"] else {
            throw XCTSkip("Set \(prefix)_* env vars to run integration tests")
        }
        let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
        driver = MySQLDriver()
        try await driver.connect(
            profile: ConnectionProfile(name: "test", kind: kind, host: host, port: port, database: db,
                                       username: user, tlsMode: .disable),
            secrets: Secrets(databasePassword: env["\(prefix)_PASSWORD"]),
            endpoint: NetworkEndpoint(host: host, port: port))
        _ = try await driver.execute("DROP TABLE IF EXISTS session_probe")
        _ = try await driver.execute("""
            CREATE TABLE session_probe (id INT PRIMARY KEY, name VARCHAR(50), raw VARBINARY(10), flags BIT(9)) ENGINE=InnoDB
            """)
        _ = try await driver.execute("INSERT INTO session_probe VALUES (1, 'a', X'00FF', 257), (2, 'b', NULL, NULL)")
    }

    override func tearDown() async throws {
        guard let driver else { return }
        _ = try? await driver.execute("DROP TABLE IF EXISTS session_probe")
        await driver.close()
    }

    private func names(_ driver: any DatabaseDriver) async throws -> [String?] {
        try await driver.execute("SELECT name FROM session_probe ORDER BY id", maxRows: nil).rows.map { $0[0].text }
    }

    // MARK: Results

    func testEmptyResultKeepsItsColumns() async throws {
        let result = try await driver.execute("SELECT id, name AS label FROM session_probe WHERE id < 0")
        XCTAssertEqual(result.columns.map(\.name), ["id", "label"])
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertTrue(result.returnsRows)
        XCTAssertNil(result.rowsAffected)
    }

    func testAffectedRowsAndOrigin() async throws {
        let update = try await driver.execute("UPDATE session_probe SET name = 'x'")
        XCTAssertEqual(update.rowsAffected, 2)
        XCTAssertFalse(update.returnsRows)
        let select = try await driver.execute("SELECT p.*, 1 AS one FROM session_probe p")
        XCTAssertEqual(select.columns.first?.origin, .name(schema: "shop", table: "session_probe"))
        XCTAssertNil(select.columns.last?.origin)
    }

    func testBinaryAndBitValues() async throws {
        let result = try await driver.execute("SELECT raw, flags FROM session_probe ORDER BY id")
        XCTAssertEqual(result.columns.map(\.typeName), ["varbinary", "bit"])
        XCTAssertEqual(result.rows, [[Cell("0x00ff"), Cell("257")], [.null, .null]])
        // …and the literals they turn into find the same row again.
        let dialect = kind.dialect
        let raw = SQLTypes.literal("0x00ff", typeName: "varbinary", dialect: dialect)
        let flags = SQLTypes.literal("257", typeName: "bit", dialect: dialect)
        let found = try await driver.execute("SELECT id FROM session_probe WHERE raw = \(raw) AND flags = \(flags)")
        XCTAssertEqual(found.rows, [[Cell("1")]])
    }

    func testLiteralsSurviveTheRoundTrip() async throws {
        for text in [#"C:\new\"#, "it's", "100%_\\", "řádek\n2", "\u{0}"] {
            let literal = SQLTypes.literal(text, typeName: "varchar", dialect: kind.dialect)
            let result = try await driver.execute("SELECT \(literal)")
            XCTAssertEqual(result.rows[0][0].text, text)
        }
    }

    func testRowCapStopsTheServer() async throws {
        let cross = "information_schema.columns a CROSS JOIN information_schema.columns b"
        let start = ContinuousClock.now
        let capped = try await driver.execute("SELECT a.table_name FROM \(cross)", maxRows: 10)
        XCTAssertEqual(capped.rows.count, 10)
        XCTAssertTrue(capped.isTruncated)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        // The cap must not leak into the statements after it.
        let all = try await driver.execute("SELECT id FROM session_probe")
        XCTAssertEqual(all.rows.count, 2)
        let exact = try await driver.execute("SELECT id FROM session_probe", maxRows: 2)
        XCTAssertFalse(exact.isTruncated)
        _ = try await driver.execute("INSERT INTO session_probe (id) SELECT id + 10 FROM session_probe", maxRows: 0)
        let count = try await driver.execute("SELECT count(*) FROM session_probe", maxRows: 5)
        XCTAssertEqual(count.rows[0][0].text, "4")
    }

    /// A value past 16 MB comes in several packets.
    func testValueLongerThanOnePacket() async throws {
        let size = 20_000_000
        guard let row = try await driver.execute("SELECT @@max_allowed_packet").rows.first?.first?.text,
              Int(row)! > size else { throw XCTSkip("max_allowed_packet is too small") }
        let result = try await driver.execute("SELECT REPEAT('x', \(size)), 'end'")
        XCTAssertEqual(result.rows[0][0].text?.utf8.count, size)
        XCTAssertEqual(result.rows[0][1].text, "end")
    }

    func testErrorsCarryTheServersMessageAndCode() async throws {
        do {
            _ = try await driver.execute("SELECT * FROM no_such_table")
            XCTFail("expected an error")
        } catch DatabaseError.queryFailed(let message) {
            XCTAssertTrue(message.contains("no_such_table"), message)
            XCTAssertTrue(message.contains("1146") && message.contains("42S02"), message)
        }
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
    }

    // MARK: Schema changes

    /// `MODIFY COLUMN` replaces the whole definition, so what the user didn't touch has
    /// to be in the statement — checked by what the server says the column is after it.
    func testProcedures() async throws {
        for name in ["probe_rows", "probe_change"] { _ = try await driver.execute("DROP PROCEDURE IF EXISTS \(name)") }
        _ = try await driver.execute("CREATE PROCEDURE probe_rows() SELECT 1")
        _ = try await driver.execute("CREATE PROCEDURE probe_change() UPDATE session_probe SET name = 'called'")
        _ = try await driver.execute("CALL probe_change()")
        let changed = try await names(driver)
        XCTAssertEqual(changed, ["called", "called"])
        do {
            _ = try await driver.execute("CALL probe_rows()")
            XCTFail("returned rows")
        } catch DatabaseError.queryFailed(let message) {
            XCTAssertTrue(message.contains("Tessera can't show"), message)
        }
        for name in ["probe_rows", "probe_change"] { _ = try await driver.execute("DROP PROCEDURE \(name)") }
    }

    func testChangingAColumnKeepsTheRestOfIt() async throws {
        _ = try await driver.execute("DROP TABLE IF EXISTS ddl_probe")
        _ = try await driver.execute("""
            CREATE TABLE ddl_probe (
              id INT UNSIGNED NOT NULL AUTO_INCREMENT COMMENT 'it''s, (the) key' PRIMARY KEY,
              price DECIMAL(10,2) NOT NULL DEFAULT 1.50 COMMENT 'NOT NULL',
              name VARCHAR(20) CHARACTER SET latin1 COLLATE latin1_bin DEFAULT NULL,
              seen TIMESTAMP NULL DEFAULT NULL ON UPDATE CURRENT_TIMESTAMP)
            """)
        func column(_ name: String) async throws -> String {
            try await driver.execute("""
                SELECT CONCAT_WS('|', column_type, is_nullable, COALESCE(column_default, '-'), extra, column_comment,
                                 COALESCE(collation_name, '-'))
                FROM information_schema.columns WHERE table_schema = DATABASE()
                  AND table_name = 'ddl_probe' AND column_name = '\(name)'
                """).rows[0][0].text ?? ""
        }
        func definition(_ name: String) async throws -> MySQLColumnDefinition? {
            let show = try XCTUnwrap(SchemaDDL.showCreateTable("ddl_probe", schema: nil, for: kind))
            let created = try await driver.execute(show).rows[0][1].text ?? ""
            return MySQLColumnDefinition(createTable: created, column: name, syntax: kind.dialect.syntax)
        }
        func retype(_ name: String, _ type: String) async throws {
            let current = try await definition(name)
            _ = try await driver.execute(try XCTUnwrap(SchemaDDL.changeColumnType(
                name, to: type, current: current, schema: nil, table: "ddl_probe", for: kind)))
        }
        func nullability(_ name: String, _ isNullable: Bool) async throws {
            let current = try await definition(name)
            _ = try await driver.execute(try XCTUnwrap(SchemaDDL.setColumnNullability(
                name, isNullable: isNullable, current: current, schema: nil, table: "ddl_probe", for: kind)))
        }

        let id = try await column("id"), price = try await column("price")
        let name = try await column("name"), seen = try await column("seen")
        try await retype("id", "bigint unsigned")
        try await retype("name", "varchar(50)")
        try await nullability("price", true)
        let newID = try await column("id"), newName = try await column("name"), nullablePrice = try await column("price")
        XCTAssertTrue(newID.hasPrefix("bigint"), newID)
        XCTAssertEqual(newID.split(separator: "|").dropFirst(), id.split(separator: "|").dropFirst())
        XCTAssertEqual(newName, name.replacingOccurrences(of: "varchar(20)", with: "varchar(50)"))
        XCTAssertEqual(nullablePrice, price.replacingOccurrences(of: "|NO|", with: "|YES|"))
        // There and back again leaves the column as it was.
        try await nullability("price", false)
        try await nullability("seen", false)
        try await nullability("seen", true)
        let oldPrice = try await column("price"), oldSeen = try await column("seen")
        XCTAssertEqual(oldPrice, price)
        XCTAssertEqual(oldSeen.split(separator: "|")[1], seen.split(separator: "|")[1])
        _ = try await driver.execute("DROP TABLE ddl_probe")
    }

    // MARK: Transactions

    func testTransactionBelongsToItsOwnSession() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await console.execute("BEGIN", maxRows: nil)
        _ = try await console.execute("UPDATE session_probe SET name = 'mine' WHERE id = 1", maxRows: nil)
        var state = await console.transactionState()
        XCTAssertEqual(state, .open)
        let outside = try await names(driver)
        XCTAssertEqual(outside, ["a", "b"], "uncommitted work must not show elsewhere")
        _ = try await console.execute("ROLLBACK", maxRows: nil)
        state = await console.transactionState()
        XCTAssertEqual(state, .none)
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    /// With autocommit off every statement opens a transaction, whatever its text.
    func testAutocommitOffIsSeenAsAnOpenTransaction() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await console.execute("SET autocommit = 0", maxRows: nil)
        _ = try await console.execute("UPDATE session_probe SET name = 'x'", maxRows: nil)
        let state = await console.transactionState()
        XCTAssertEqual(state, .open)
        await console.close()
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
    }

    func testEditInsideTheUsersTransactionStaysTheirs() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        _ = try await console.execute("BEGIN", maxRows: nil)
        _ = try await console.execute("UPDATE session_probe SET name = 'first' WHERE id = 1", maxRows: nil)
        let counts = try await console.executeTransaction([
            TransactionStep(sql: "UPDATE session_probe SET name = 'second' WHERE id = 2", expectedRows: 1)])
        XCTAssertEqual(counts, [1])
        do {
            try await console.executeTransaction([TransactionStep(sql: "DELETE FROM session_probe", expectedRows: 1)])
            XCTFail("expected a refusal")
        } catch DatabaseError.tooManyRows(let expected, let actual, _) {
            XCTAssertEqual([expected, actual], [1, 2])
        }
        let inside = try await names(console)
        XCTAssertEqual(inside, ["first", "second"])
        let outside = try await names(driver)
        XCTAssertEqual(outside, ["a", "b"])
        _ = try await console.execute("ROLLBACK", maxRows: nil)
        await console.close()
    }

    func testEditsAreAllOrNothing() async throws {
        do {
            try await driver.executeTransaction([
                TransactionStep(sql: "UPDATE session_probe SET name = 'x' WHERE id = 1", expectedRows: 1),
                TransactionStep(sql: "INSERT INTO session_probe (id) VALUES (2)", expectedRows: 1)])
            XCTFail("expected a duplicate key")
        } catch DatabaseError.queryFailed {}
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
        // Saving the value that is already there found the row, even if nothing changed.
        let counts = try await driver.executeTransaction([
            TransactionStep(sql: "UPDATE session_probe SET name = 'a' WHERE id = 1", expectedRows: 1),
            TransactionStep(sql: "UPDATE session_probe SET name = 'a' WHERE id = 99", expectedRows: 1)])
        XCTAssertEqual(counts, [1, 0])
    }

    func testReadOnlySessionCannotWrite() async throws {
        let session = try await driver.dedicatedSession(readOnly: true)
        let read = try await names(session)
        XCTAssertEqual(read, ["a", "b"])
        do {
            _ = try await session.execute("DELETE FROM session_probe", maxRows: nil)
            XCTFail("expected a refusal")
        } catch DatabaseError.queryFailed {}
        await session.close()
    }

    // MARK: Losing and stopping

    private func connectionID(_ driver: any DatabaseDriver) async throws -> String {
        try await driver.execute("SELECT CONNECTION_ID()", maxRows: nil).rows[0][0].text!
    }

    func testDroppedConnectionIsReopenedUnlessItHeldState() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        var id = try await connectionID(console)
        _ = try await driver.execute("KILL \(id)")
        try await Task.sleep(for: .milliseconds(200))
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])

        _ = try await console.execute("BEGIN", maxRows: nil)
        id = try await connectionID(console)
        _ = try await driver.execute("KILL \(id)")
        try await Task.sleep(for: .milliseconds(200))
        do {
            _ = try await console.execute("SELECT 1", maxRows: nil)
            XCTFail("the lost transaction must be reported")
        } catch DatabaseError.sessionLost {}
        let state = await console.transactionState()
        XCTAssertEqual(state, .none)
        let again = try await names(console)
        XCTAssertEqual(again, ["a", "b"])
        await console.close()
    }

    func testCancelStopsTheQueryAndKeepsTheSession() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let running = Task { try await console.execute("SELECT count(*) FROM information_schema.columns a, information_schema.columns b, information_schema.columns c", maxRows: nil) }
        try await Task.sleep(for: .milliseconds(400))
        running.cancel()
        do {
            _ = try await running.value
            XCTFail("expected a cancellation")
        } catch DatabaseError.cancelled {}
        let after = try await names(console)
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    /// Data views share one connection; stopping one must not stop another.
    func testCancellingAWaitingQueryLeavesTheRunningOneAlone() async throws {
        let driver = driver!
        let running = Task { try await driver.execute("SELECT SLEEP(1)") }
        try await Task.sleep(for: .milliseconds(200))
        let waiting = Task { try await driver.execute("SELECT 1") }
        try await Task.sleep(for: .milliseconds(100))
        waiting.cancel()
        let slept = try await running.value
        XCTAssertEqual(slept.rows, [[Cell("0")]], "SLEEP returns 1 when it was interrupted")
        do {
            _ = try await waiting.value
            XCTFail("expected a cancellation")
        } catch DatabaseError.cancelled {}
    }

    func testCancelledEditIsRolledBack() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let saving = Task {
            try await console.executeTransaction([
                TransactionStep(sql: "UPDATE session_probe SET name = 'x'"), TransactionStep(sql: "DO SLEEP(20)")])
        }
        try await Task.sleep(for: .milliseconds(300))
        saving.cancel()
        _ = try? await saving.value
        let state = await console.transactionState()
        XCTAssertEqual(state, .none)
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
        await console.close()
    }

    func testCloseDoesNotWaitForARunningQuery() async throws {
        let console = try await driver.dedicatedSession(readOnly: false)
        let running = Task { try await console.execute("SELECT SLEEP(20)", maxRows: nil) }
        try await Task.sleep(for: .milliseconds(300))
        let start = ContinuousClock.now
        await console.close()
        _ = try? await running.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
    }

    func testStreamStopsWhenItsSinkFails() async throws {
        final class FullDisk: RowSink, @unchecked Sendable {
            struct Failure: Error {}
            func begin(columns: [ColumnDescriptor]) throws {}
            func write(_ rows: [[Cell]]) throws { throw Failure() }
            func finish() throws {}
        }
        let start = ContinuousClock.now
        do {
            try await driver.stream("SELECT a.* FROM information_schema.columns a, information_schema.columns b",
                                    batchSize: 10, into: FullDisk())
            XCTFail("expected the sink's error")
        } catch is FullDisk.Failure {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
        let after = try await names(driver)
        XCTAssertEqual(after, ["a", "b"])
    }

    /// The plan has to be that of the query as written, not cut off like the last result.
    func testExplainIgnoresTheRowCapOfTheLastQuery() async throws {
        let limit = "SHOW SESSION VARIABLES LIKE 'sql_select_limit'"
        let usual = try await driver.execute(limit, maxRows: nil).rows
        _ = try await driver.execute("SELECT * FROM session_probe", maxRows: 1)
        let capped = try await driver.execute(limit, maxRows: nil).rows
        XCTAssertEqual(capped.first?.last?.text, "2")
        _ = try await driver.execute("EXPLAIN SELECT * FROM session_probe ORDER BY name", maxRows: 1)
        let after = try await driver.execute(limit, maxRows: nil).rows
        XCTAssertEqual(after.first?.last?.text, usual.first?.last?.text)
    }

    /// A stop that comes too late for the export must not end what runs next.
    func testFailedExportLeavesTheNextStatementAlone() async throws {
        final class FullDisk: RowSink, @unchecked Sendable {
            struct Failure: Error {}
            func begin(columns: [ColumnDescriptor]) throws {}
            func write(_ rows: [[Cell]]) throws { throw Failure() }
            func finish() throws {}
        }
        for _ in 0..<5 {
            do {
                try await driver.stream("SELECT id FROM session_probe", batchSize: 1, into: FullDisk())
                XCTFail("expected the sink's error")
            } catch is FullDisk.Failure {}
            let slept = try await driver.execute("SELECT SLEEP(0.3)", maxRows: nil)
            XCTAssertEqual(slept.rows.first?.first?.text, "0")
        }
    }

    /// The test servers listen on IPv4 only, and `localhost` resolves to `::1` first.
    func testLocalhostFallsBackToTheAddressThatAnswers() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["\(prefix)_HOST"] == "127.0.0.1" else { throw XCTSkip("Needs a local server") }
        let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
        let profile = ConnectionProfile(name: "t", kind: kind, host: "localhost", port: port,
                                        database: env["\(prefix)_DB"]!, username: env["\(prefix)_USER"]!)
        let secrets = Secrets(databasePassword: env["\(prefix)_PASSWORD"])
        let driver = MySQLDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: NetworkEndpoint(host: "localhost", port: port))
        let one = try await driver.execute("SELECT 1", maxRows: nil)
        XCTAssertEqual(one.rows[0][0].text, "1")
        await driver.close()

        do {
            try await driver.connect(profile: profile, secrets: secrets,
                                     endpoint: NetworkEndpoint(host: "no-such-host.invalid", port: port))
            XCTFail("expected a failure")
        } catch DatabaseError.connectionFailed(let message) {
            XCTAssertTrue(message.contains("no-such-host.invalid"), message)
        }
    }

    func testGeneratedColumnsAreLeftToTheServer() async throws {
        let driver = driver!
        _ = try await driver.execute("DROP TABLE IF EXISTS generated_probe")
        _ = try await driver.execute("""
            CREATE TABLE generated_probe (id INT AUTO_INCREMENT PRIMARY KEY, a INT, made DATETIME DEFAULT CURRENT_TIMESTAMP,
                                          v INT AS (a * 2) VIRTUAL, s INT AS (a * 3) STORED)
            """)
        let tree = try await driver.fetchSchema()
        let columns = tree.schemas.flatMap(\.tables).first { $0.name == "generated_probe" }?.columns ?? []
        XCTAssertEqual(columns.map(\.isAutoIncrement), [true, false, false, true, true])
        _ = try await driver.execute("DROP TABLE generated_probe")
    }

    func testDumpRoundTrip() async throws {
        let runner = DumpRunner()
        guard let dump = await runner.locateBest(kind: kind, serverMajor: nil, override: nil),
              let client = await runner.locateBest(named: RestoreTool.binaryName(for: kind, input: .plainSQL),
                                                   engine: kind, serverMajor: nil, override: nil) else {
            throw XCTSkip("The MySQL client tools are not installed")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("my-dump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let env = ProcessInfo.processInfo.environment
        // By name: the client's shortcut to the local socket would miss the container.
        let connection = DumpConnection(host: "localhost", port: Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306,
                                        user: env["\(prefix)_USER"]!, database: env["\(prefix)_DB"]!,
                                        password: env["\(prefix)_PASSWORD"])
        let driver = driver!
        _ = try await driver.execute("DROP TABLE IF EXISTS dump_probe")
        _ = try await driver.execute("CREATE TABLE dump_probe (id INT PRIMARY KEY, path TEXT, raw VARBINARY(20)) CHARACTER SET utf8mb4")
        _ = try await driver.execute(#"INSERT INTO dump_probe VALUES (1, 'C:\\new\r\n''x'' 🎉', X'00FF0D0A1A')"#)
        func content() async throws -> [String?] {
            try await driver.execute("SELECT path, HEX(raw) FROM dump_probe").rows.flatMap { $0.map(\.text) }
        }
        let expected = try await content()
        for (name, options) in [("a.sql", DumpOptions()), ("a.sql.gz", DumpOptions(gzip: true))] {
            var options = options
            options.tables = ["dump_probe"]
            let file = folder.appendingPathComponent(name)
            let dumped = await runner.dump(engine: kind, binaryPath: dump, connection: connection, options: options, to: file)
            XCTAssertEqual(dumped, .succeeded)
            if !options.gzip, dumped == .succeeded {
                XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("DROP TABLE"))
            }
            let refused = await runner.restore(engine: kind, binaryPath: client, connection: connection,
                                               input: .detect(file: file), from: file, options: RestoreOptions())
            guard case .failed(.tool) = refused else { return XCTFail("\(refused)") }
            _ = try await driver.execute("DROP TABLE dump_probe")
            let restored = await runner.restore(engine: kind, binaryPath: client, connection: connection,
                                                input: .detect(file: file), from: file, options: RestoreOptions())
            XCTAssertEqual(restored, .succeeded)
            let after = try await content()
            XCTAssertEqual(after, expected)
        }
        _ = try await driver.execute("DROP TABLE dump_probe")
    }

    func testAccountWithoutAPassword() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let user = env["\(prefix)_EMPTY_USER"] else {
            throw XCTSkip("Set \(prefix)_EMPTY_USER to an account without a password")
        }
        let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
        func profile(_ user: String, _ tls: TLSMode) -> ConnectionProfile {
            ConnectionProfile(name: "empty", kind: kind, host: env["\(prefix)_HOST"]!, port: port,
                              database: env["\(prefix)_DB"]!, username: user, tlsMode: tls)
        }
        let endpoint = NetworkEndpoint(host: env["\(prefix)_HOST"]!, port: port)
        for tls in [TLSMode.disable, .prefer] {
            let session = MySQLDriver()
            try await session.connect(profile: profile(user, tls), secrets: Secrets(databasePassword: ""), endpoint: endpoint)
            let who = try await session.execute("SELECT CURRENT_USER(), DATABASE()")
            XCTAssertEqual(who.rows[0].map(\.text), ["\(user)@%", env["\(prefix)_DB"]!])
            await session.close()
        }
        // An account that has one stays shut.
        do {
            try await MySQLDriver().connect(profile: profile(env["\(prefix)_USER"]!, .disable), secrets: Secrets(), endpoint: endpoint)
            XCTFail("logged in without the password")
        } catch DatabaseError.connectionFailed(let message) {
            XCTAssertTrue(message.contains("1045"), message)
        }
    }

    func testRequiredTLSNeverFallsBackToPlainText() async throws {
        let env = ProcessInfo.processInfo.environment
        let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
        let session = MySQLDriver()
        do {
            try await session.connect(
                profile: ConnectionProfile(name: "tls", kind: kind, host: env["\(prefix)_HOST"]!, port: port,
                                           database: env["\(prefix)_DB"]!, username: env["\(prefix)_USER"]!,
                                           tlsMode: .require),
                secrets: Secrets(databasePassword: env["\(prefix)_PASSWORD"]),
                endpoint: NetworkEndpoint(host: env["\(prefix)_HOST"]!, port: port))
            let cipher = try await session.execute("SHOW STATUS LIKE 'Ssl_cipher'")
            XCTAssertFalse(cipher.rows[0][1].text?.isEmpty ?? true, "connected without encryption")
        } catch DatabaseError.connectionFailed(let message) {
            XCTAssertTrue(message.contains("TLS"), message)
        }
        await session.close()
    }
}

final class MariaDBSessionTests: MySQLSessionTests {
    override var kind: DatabaseKind { .mariadb }
    override var prefix: String { "TESSERA_MARIADB" }
}
