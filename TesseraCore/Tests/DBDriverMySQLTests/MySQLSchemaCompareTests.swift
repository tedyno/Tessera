import XCTest
import DBKit
@testable import DBDriverMySQL

/// Compares two databases of a live server and runs the script that should make them alike.
class MySQLSchemaCompareTests: XCTestCase {
    var kind: DatabaseKind { .mysql }
    var prefix: String { "TESSERA_MYSQL" }

    private var admin: MySQLDriver!
    private var databases: [String: MySQLDriver] = [:]
    static let source = "tessera_compare_source", target = "tessera_compare_target"

    private func connect(_ database: String?) async throws -> MySQLDriver {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["\(prefix)_HOST"], let user = env["\(prefix)_USER"], let home = env["\(prefix)_DB"] else {
            throw XCTSkip("Set \(prefix)_* env vars to run integration tests")
        }
        let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
        let driver = MySQLDriver()
        try await driver.connect(
            profile: ConnectionProfile(name: "test", kind: kind, host: host, port: port, database: database ?? home,
                                       username: user, tlsMode: .disable),
            secrets: Secrets(databasePassword: env["\(prefix)_PASSWORD"]),
            endpoint: NetworkEndpoint(host: host, port: port))
        return driver
    }

    override func setUp() async throws {
        let driver = try await connect(nil)
        for name in [Self.source, Self.target] {
            _ = try await driver.execute("DROP DATABASE IF EXISTS \(name)")
            do {
                _ = try await driver.execute("CREATE DATABASE \(name) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
            } catch {
                await driver.close()
                throw XCTSkip("The test user may not create databases: \(error)")
            }
            databases[name] = try await connect(name)
        }
        admin = driver
    }

    override func tearDown() async throws {
        guard let admin else { return }
        for (name, driver) in databases {
            await driver.close()
            _ = try? await admin.execute("DROP DATABASE IF EXISTS \(name)")
        }
        await admin.close()
    }

    func run(_ sql: String, on name: String) async throws {
        for statement in SQLScript.statements(in: sql, syntax: .mysql) {
            do { _ = try await databases[name]!.execute(statement, maxRows: nil) } catch {
                XCTFail("\(error)\nin: \(statement)")
                throw error
            }
        }
    }

    private func withSession<T>(_ name: String, _ work: (any DatabaseDriver) async throws -> T) async throws -> T {
        let session = try await databases[name]!.dedicatedSession(readOnly: true)
        do {
            let result = try await work(session)
            await session.close()
            return result
        } catch {
            await session.close()
            throw error
        }
    }

    func compare() async throws -> SchemaComparison {
        let source = try await withSession(Self.source) { try await SchemaReader.describe($0, engine: kind) }
        let target = try await withSession(Self.target) { try await SchemaReader.describe($0, engine: kind) }
        return SchemaComparison(source: source, target: target)
    }

    func script(_ comparison: SchemaComparison) async throws -> String {
        let statements = try await withSession(Self.source) {
            try await SchemaReader.createStatements(for: SchemaSyncScript.tablesToPrint(for: comparison), $0, engine: kind)
        }
        return SchemaSyncScript.text(for: comparison, createStatements: statements, sourceName: "a", targetName: "b")
    }

    static let sourceSQL = """
        CREATE TABLE customer (
            id bigint unsigned NOT NULL AUTO_INCREMENT PRIMARY KEY, email varchar(200) NOT NULL DEFAULT 'a''b',
            balance decimal(12,4) NOT NULL DEFAULT 0, state enum('new','it''s') DEFAULT 'new', active tinyint(1) NOT NULL DEFAULT 1,
            code char(3) CHARACTER SET ascii COLLATE ascii_bin, note text COMMENT 'it''s; a note', data json,
            changed timestamp NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
            twice decimal(13,4) GENERATED ALWAYS AS (balance * 2) STORED,
            flags bit(4) DEFAULT b'101', UNIQUE KEY one_email (email), KEY by_note (note(10), state),
            CONSTRAINT positive CHECK (balance >= 0)) ENGINE=InnoDB;
        INSERT INTO customer (email) VALUES ('x@y'), ('z@y');
        CREATE TABLE line (a int, b int, qty int NOT NULL DEFAULT '1', PRIMARY KEY (a, b)) ENGINE=InnoDB;
        CREATE TABLE deal (
            id int NOT NULL AUTO_INCREMENT PRIMARY KEY, customer bigint unsigned NOT NULL, line_a int, line_b int, words text,
            CONSTRAINT deal_customer FOREIGN KEY (customer) REFERENCES customer (id) ON DELETE CASCADE,
            CONSTRAINT deal_line FOREIGN KEY (line_a, line_b) REFERENCES line (a, b) ON UPDATE CASCADE ON DELETE SET NULL,
            FULLTEXT KEY words_text (words)) ENGINE=InnoDB;
        CREATE VIEW b_names AS SELECT id, email FROM customer WHERE balance > 0;
        CREATE VIEW a_names AS SELECT email FROM b_names;
        """

    private func summary(_ comparison: SchemaComparison) -> [String] { comparison.objects.map { "\($0.id) \($0.change) \($0.items)" } }

    func testIdenticalDatabasesShowNoDifference() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        try await run(Self.sourceSQL, on: Self.target)
        let comparison = try await compare()
        XCTAssertEqual(summary(comparison), [])
        XCTAssertEqual(comparison.identicalCount, 5)
    }

    func testScriptBuildsEverythingInAnEmptyDatabase() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        let script = try await script(try await compare())
        XCTAssertFalse(script.contains("AUTO_INCREMENT="), script)
        try await run(script, on: Self.target)
        let left = try await compare()
        XCTAssertEqual(summary(left), [], script)
    }

    func testScriptBringsAnOlderDatabaseUpToDate() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        try await run("""
            CREATE TABLE customer (
                id int unsigned NOT NULL, email varchar(100) DEFAULT 'x', balance int DEFAULT 5, state enum('new') DEFAULT 'new',
                code char(3), note text, old_column int, UNIQUE KEY old_name (email), KEY by_note (note(20)),
                CONSTRAINT positive CHECK (balance >= 5)) ENGINE=MyISAM COLLATE utf8mb4_general_ci;
            INSERT INTO customer (id, email, balance, note) VALUES (7, 'x@y', 6, 'příliš');
            CREATE TABLE line (a int, b int, qty bigint, PRIMARY KEY (b, a)) ENGINE=InnoDB;
            CREATE TABLE deal (id int NOT NULL AUTO_INCREMENT PRIMARY KEY, customer bigint unsigned NOT NULL, line_a int, line_b int,
                KEY by_line (line_b, line_a), CONSTRAINT deal_line FOREIGN KEY (line_b, line_a) REFERENCES line (b, a)) ENGINE=InnoDB;
            CREATE TABLE leftover (id int);
            CREATE VIEW b_names AS SELECT id FROM customer;
            """, on: Self.target)
        let script = try await script(try await compare())
        // The row needs its parents before the keys of `deal` would hold; there are none.
        try await run(script, on: Self.target)

        let left = try await compare()
        XCTAssertTrue(left.objects.allSatisfy { $0.change == .onlyInTarget || $0.items.allSatisfy { $0.change == .onlyInTarget } },
                      "\(summary(left))\n\(script)")
        XCTAssertEqual(left.objects.flatMap { $0.items.map(\.name) }.sorted(), ["by_line", "old_column"], script)
        let kept = try await databases[Self.target]!.execute("SELECT id, email, balance, note, twice FROM customer")
        XCTAssertEqual(kept.rows.map { $0.map(\.text) }, [["7", "x@y", "6.0000", "příliš", "12.0000"]])

        let removals = script.components(separatedBy: "data included:\n")[1]
            .split(separator: "\n").map { $0.dropFirst(3) }.joined(separator: "\n")
        try await run(removals, on: Self.target)
        let end = try await compare()
        XCTAssertEqual(summary(end), [])
    }

    /// Left out, they would go back to the default: the view would read with the rights of
    /// whoever ran the script.
    func testForeignKeyAndAccentedTextSurviveTheScript() async throws {
        func tables(_ type: String) -> String {
            """
            CREATE TABLE rodič (id \(type) NOT NULL PRIMARY KEY);
            CREATE TABLE dítě (id int PRIMARY KEY, rodič \(type), CONSTRAINT vazba FOREIGN KEY (rodič) REFERENCES rodič (id) ON DELETE CASCADE);
            """
        }
        try await run(tables("bigint") + """
            CREATE TABLE zákazník (id int PRIMARY KEY, n int, jméno varchar(20) NOT NULL DEFAULT 'Žluťoučký',
                                   CONSTRAINT délka CHECK (jméno <> 'kůň ''x'' é'), CONSTRAINT meze CHECK (n > -9 OR n IN (-3, 4)));
            """, on: Self.source)
        try await run(tables("int") + """
            INSERT INTO rodič VALUES (1);
            INSERT INTO dítě VALUES (1, 1);
            CREATE TABLE zákazník (id int PRIMARY KEY, n int, jméno varchar(20) NOT NULL);
            """, on: Self.target)
        try await run(try await script(try await compare()), on: Self.target)
        let after = try await compare()
        XCTAssertTrue(after.objects.isEmpty, "\(summary(after))")
    }

    func testViewsKeepTheirSecurityAndCheckOption() async throws {
        try await run("""
            CREATE TABLE t (id int PRIMARY KEY, name varchar(9));
            CREATE SQL SECURITY INVOKER VIEW v AS SELECT id, name FROM t WHERE id > 0 WITH LOCAL CHECK OPTION;
            CREATE SQL SECURITY INVOKER VIEW w AS SELECT id FROM t;
            """, on: Self.source)
        try await run("""
            CREATE TABLE t (id int PRIMARY KEY, name varchar(9));
            CREATE SQL SECURITY INVOKER VIEW v AS SELECT id FROM t;
            CREATE VIEW w AS SELECT id FROM t;
            """, on: Self.target)
        let comparison = try await compare()
        XCTAssertEqual(comparison.objects.map(\.name.name), ["v", "w"])
        XCTAssertEqual(comparison.objects[1].items.map(\.source), ["SQL SECURITY INVOKER"])
        let script = try await script(comparison)
        try await run(script, on: Self.target)
        let left = try await compare()
        XCTAssertEqual(summary(left), [], script)
        let views = try await databases[Self.target]!.execute("""
            SELECT SECURITY_TYPE, CHECK_OPTION FROM information_schema.VIEWS WHERE TABLE_SCHEMA = DATABASE() ORDER BY TABLE_NAME
            """)
        XCTAssertEqual(views.rows.map { $0.map(\.text) }, [["INVOKER", "LOCAL"], ["INVOKER", "NONE"]])
    }
}

/// The two report the same structure in different words.
final class MySQLAgainstMariaDBTests: XCTestCase {
    private func describe(_ prefix: String, _ kind: DatabaseKind) async throws -> SchemaDescription {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["\(prefix)_HOST"], let user = env["\(prefix)_USER"], let home = env["\(prefix)_DB"] else {
            throw XCTSkip("Set TESSERA_MYSQL_* and TESSERA_MARIADB_* env vars to run this test")
        }
        func connect(_ database: String) async throws -> MySQLDriver {
            let port = Int(env["\(prefix)_PORT"] ?? "3306") ?? 3306
            let driver = MySQLDriver()
            try await driver.connect(
                profile: ConnectionProfile(name: "test", kind: kind, host: host, port: port, database: database,
                                           username: user, tlsMode: .disable),
                secrets: Secrets(databasePassword: env["\(prefix)_PASSWORD"]), endpoint: NetworkEndpoint(host: host, port: port))
            return driver
        }
        let admin = try await connect(home)
        let name = "tessera_compare_family"
        _ = try await admin.execute("DROP DATABASE IF EXISTS \(name)")
        _ = try await admin.execute("CREATE DATABASE \(name) CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci")
        let driver = try await connect(name)
        for statement in SQLScript.statements(in: MySQLSchemaCompareTests.sourceSQL, syntax: .mysql) {
            _ = try await driver.execute(statement)
        }
        let description = try await SchemaReader.describe(driver, engine: kind)
        await driver.close()
        _ = try await admin.execute("DROP DATABASE \(name)")
        await admin.close()
        return description
    }

    func testSameTablesShowNoDifference() async throws {
        let comparison = SchemaComparison(source: try await describe("TESSERA_MYSQL", .mysql),
                                          target: try await describe("TESSERA_MARIADB", .mariadb))
        XCTAssertEqual(comparison.objects.filter { $0.kind == .table }.map { "\($0.id) \($0.items)" }, [])
        // Where one puts parentheses and the other doesn't can't be told from a real change.
        XCTAssertEqual(comparison.objects.map(\.name.name), ["b_names"])
    }
}

final class MariaDBSchemaCompareTests: MySQLSchemaCompareTests {
    override var kind: DatabaseKind { .mariadb }
    override var prefix: String { "TESSERA_MARIADB" }

    /// A check written with a column is part of it, and changing the column must keep it.
    func testColumnChecksBelongToTheirColumn() async throws {
        try await run("CREATE TABLE t (qty bigint NOT NULL DEFAULT 2 CHECK (qty > 1), CONSTRAINT qty_top CHECK (qty < 9))", on: Self.source)
        try await run("CREATE TABLE t (qty int CHECK (qty > 0), CONSTRAINT qty_top CHECK (qty < 9))", on: Self.target)
        let comparison = try await compare()
        XCTAssertEqual(comparison.objects.flatMap(\.items).map(\.facets), [[.type, .nullability, .defaultValue, .check]])
        try await run(script(comparison), on: Self.target)
        let left = try await compare()
        XCTAssertEqual(left.objects.count, 0)
    }
}
