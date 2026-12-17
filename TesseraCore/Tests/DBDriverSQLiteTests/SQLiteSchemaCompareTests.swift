import XCTest
import DBKit
@testable import DBDriverSQLite

/// Compares two real files and runs the script that should make them alike.
final class SQLiteSchemaCompareTests: XCTestCase {
    private var source: SQLiteDriver!
    private var target: SQLiteDriver!
    private var paths: [String] = []

    private func open() async throws -> SQLiteDriver {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("tessera-test-\(UUID().uuidString).sqlite").path
        paths.append(path)
        let driver = SQLiteDriver()
        try await driver.connect(profile: ConnectionProfile(name: "test", kind: .sqlite, host: "", port: 0, database: path, username: ""),
                                 secrets: Secrets(), endpoint: NetworkEndpoint(host: "", port: 0))
        return driver
    }

    override func setUp() async throws {
        source = try await open()
        target = try await open()
    }

    override func tearDown() async throws {
        await source.close()
        await target.close()
        for path in paths { try? FileManager.default.removeItem(atPath: path) }
    }

    private func run(_ sql: String, on driver: SQLiteDriver) async throws {
        for statement in SQLScript.statements(in: sql, syntax: .sqlite) {
            do { _ = try await driver.execute(statement, maxRows: nil) } catch {
                XCTFail("\(error)\nin: \(statement)")
                throw error
            }
        }
    }

    private func describe(_ driver: SQLiteDriver) async throws -> SchemaDescription {
        let session = try await driver.dedicatedSession(readOnly: true)
        let description = try await SchemaReader.describe(session, engine: .sqlite)
        await session.close()
        return description
    }

    private func compare() async throws -> SchemaComparison {
        SchemaComparison(source: try await describe(source), target: try await describe(target))
    }

    private func unwrapped<T>(_ value: T?) throws -> T { try XCTUnwrap(value) }

    private func summary(_ comparison: SchemaComparison) -> [String] { comparison.objects.map { "\($0.id) \($0.change) \($0.items)" } }

    private static let sourceSQL = """
        CREATE TABLE customer (id INTEGER PRIMARY KEY AUTOINCREMENT, email TEXT NOT NULL COLLATE NOCASE UNIQUE, -- the login
            balance NUMERIC DEFAULT (1 + 2) CHECK (balance >= 0), twice AS (balance * 2) STORED, CHECK (email <> ''));
        CREATE TABLE "order line" (a INT, b INT, customer INT REFERENCES customer ON DELETE CASCADE, PRIMARY KEY (a, b)) WITHOUT ROWID;
        CREATE UNIQUE INDEX open_line ON "order line" (b DESC, lower(a)) WHERE customer IS NOT NULL;
        CREATE VIEW b_names (who) AS SELECT email FROM customer;
        CREATE VIEW a_names AS SELECT who FROM b_names;
        """

    func testSpellingIsNoDifference() async throws {
        try await run(Self.sourceSQL, on: source)
        try await run("""
            create table Customer ("id" integer primary key autoincrement, email text not null collate nocase unique,
                balance numeric default (1+2) check(balance>=0), twice as (balance*2) stored, check (email<>''));
            create table [order line] (a int, b int, customer int references "customer" on delete cascade, primary key(a,b)) without rowid;
            create unique index open_line on "order line"(b desc,lower(a)) where customer is not null;
            create view b_names(who) as select email from customer;
            create view a_names as select who from b_names;
            """, on: target)
        let comparison = try await compare()
        XCTAssertEqual(summary(comparison), [])
        XCTAssertEqual(comparison.identicalCount, 4)
    }

    func testEveryPartOfATableIsCompared() async throws {
        try await run(Self.sourceSQL, on: source)
        try await run("""
            CREATE TABLE customer (id INTEGER PRIMARY KEY, email TEXT, balance NUMERIC DEFAULT 3 CHECK (balance > 0),
                twice AS (balance * 3) STORED);
            CREATE TABLE "order line" (a INT, b INT, customer INT REFERENCES customer, PRIMARY KEY (b, a));
            """, on: target)
        let comparison = try await compare()
        let customer = try XCTUnwrap(comparison.objects.first { $0.name.name == "customer" })
        XCTAssertEqual(customer.items.filter { $0.kind == .column }.map { [$0.name, "\($0.facets)"] }, [
            ["id", "[DBKit.SchemaComparison.Facet.supply]"],
            ["email", "[DBKit.SchemaComparison.Facet.nullability, DBKit.SchemaComparison.Facet.collation]"],
            ["balance", "[DBKit.SchemaComparison.Facet.defaultValue]"],
            ["twice", "[DBKit.SchemaComparison.Facet.supply]"],
        ])
        XCTAssertEqual(customer.items.filter { $0.kind != .column }.map(\.kind), [.unique, .check, .check, .check])
        let line = try XCTUnwrap(comparison.objects.first { $0.name.name == "order line" })
        // Without a rowid, key columns can't be NULL.
        XCTAssertEqual(line.items.map(\.kind), [.column, .column, .primaryKey, .foreignKey, .index, .settings])
    }

    func testScriptBuildsEverythingInAnEmptyDatabase() async throws {
        try await run(Self.sourceSQL, on: source)
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        try await run(script, on: target)
        let left = try await compare()
        XCTAssertEqual(summary(left), [], script)
    }

    func testScriptAddsWhatSQLiteCanAddAndListsTheRest() async throws {
        try await run("""
            CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT, parent INT REFERENCES t (id), score INT NOT NULL DEFAULT 0 CHECK (score >= 0),
                code TEXT UNIQUE, must TEXT NOT NULL);
            CREATE INDEX by_name ON t (name, score);
            CREATE VIEW v AS SELECT name FROM t;
            """, on: source)
        try await run("""
            CREATE TABLE t (id INTEGER PRIMARY KEY, name VARCHAR(10), extra INT);
            INSERT INTO t VALUES (1, 'a', 2);
            CREATE INDEX by_name ON t (name);
            CREATE VIEW v AS SELECT id FROM t;
            """, on: target)
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        try await run(script, on: target)
        let table = try await unwrapped(compare().objects.first)
        XCTAssertEqual(table.items.map(\.name), ["name", "code", "must", "extra", ""], script)
        for line in ["column name: VARCHAR(10) to TEXT", "new column code: TEXT", "new column must: TEXT NOT NULL", "add UNIQUE (\"code\")"] {
            XCTAssertTrue(script.contains("--     \(line)\n"), "\(line) in\n\(script)")
        }
        XCTAssertFalse(script.contains("add FOREIGN KEY"), script)
        XCTAssertFalse(script.contains("add CHECK"), script)
        XCTAssertTrue(script.contains("-- ALTER TABLE \"t\" DROP COLUMN \"extra\";"), script)
    }

    /// Rows that are there already need a default SQLite can fill in by itself.
    func testDefaultsThatCannotBeAddedToRows() async throws {
        try await run("""
            CREATE TABLE p (id INTEGER PRIMARY KEY);
            CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, day TEXT DEFAULT (date('now')),
                low INT NOT NULL DEFAULT -1, word TEXT DEFAULT 'a b', raw BLOB DEFAULT x'00', none TEXT DEFAULT NULL,
                parent INT DEFAULT 1 REFERENCES p (id));
            """, on: source)
        try await run("""
            CREATE TABLE p (id INTEGER PRIMARY KEY);
            CREATE TABLE t (id INTEGER PRIMARY KEY);
            INSERT INTO t VALUES (1);
            PRAGMA foreign_keys = ON;
            """, on: target)
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        try await run(script, on: target)
        let table = try await unwrapped(compare().objects.first)
        XCTAssertEqual(table.items.filter { $0.kind == .column }.map(\.name), ["at", "day", "parent"], script)
        XCTAssertTrue(script.contains("--     new column at: TEXT"), script)
    }
}
