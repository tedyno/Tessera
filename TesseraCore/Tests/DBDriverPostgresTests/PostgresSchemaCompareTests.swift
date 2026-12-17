import XCTest
import DBKit
@testable import DBDriverPostgres

/// Compares two databases of a live server and runs the script that should make them alike.
final class PostgresSchemaCompareTests: XCTestCase {
    private var admin: PostgresDriver!
    private var databases: [String: PostgresDriver] = [:]
    private static let source = "tessera_compare_source", target = "tessera_compare_target"

    private func connect(_ database: String) async throws -> PostgresDriver {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TESSERA_PG_HOST"], let user = env["TESSERA_PG_USER"], let home = env["TESSERA_PG_DB"] else {
            throw XCTSkip("Set TESSERA_PG_* env vars to run Postgres integration tests")
        }
        let port = Int(env["TESSERA_PG_PORT"] ?? "5432") ?? 5432
        let driver = PostgresDriver()
        try await driver.connect(
            profile: ConnectionProfile(name: "test", kind: .postgres, host: host, port: port,
                                       database: database.isEmpty ? home : database, username: user, tlsMode: .disable),
            secrets: Secrets(databasePassword: env["TESSERA_PG_PASSWORD"]),
            endpoint: NetworkEndpoint(host: host, port: port))
        return driver
    }

    override func setUp() async throws {
        admin = try await connect("")
        for name in [Self.source, Self.target] {
            _ = try await admin.execute("DROP DATABASE IF EXISTS \(name) WITH (FORCE)")
            _ = try await admin.execute("CREATE DATABASE \(name)")
            databases[name] = try await connect(name)
        }
    }

    override func tearDown() async throws {
        guard let admin else { return }
        for (name, driver) in databases {
            await driver.close()
            _ = try? await admin.execute("DROP DATABASE IF EXISTS \(name) WITH (FORCE)")
        }
        await admin.close()
    }

    private func run(_ sql: String, on name: String) async throws {
        let session = try await databases[name]!.dedicatedSession(readOnly: false)
        for statement in SQLScript.statements(in: sql, syntax: .postgres) {
            do { _ = try await session.execute(statement, maxRows: nil) } catch {
                await session.close()
                XCTFail("\(error)\nin: \(statement)")
                throw error
            }
        }
        await session.close()
    }

    private func describe(_ name: String) async throws -> SchemaDescription {
        let session = try await databases[name]!.dedicatedSession(readOnly: true)
        do {
            let description = try await SchemaReader.describe(session, engine: .postgres)
            await session.close()
            return description
        } catch {
            await session.close()
            throw error
        }
    }

    private func compare() async throws -> SchemaComparison {
        SchemaComparison(source: try await describe(Self.source), target: try await describe(Self.target))
    }

    private static let sourceSQL = """
        CREATE SCHEMA sales;
        CREATE TYPE public.mood AS ENUM ('calm', 'sad', 'ok', 'it''s fine', 'happy');
        CREATE TYPE sales.stage AS ENUM ('lead', 'won');
        CREATE SEQUENCE public.ticket AS integer INCREMENT BY 5 START WITH 100;
        CREATE TABLE public."Customer" (
            id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, email varchar(200) NOT NULL DEFAULT 'a''b',
            balance numeric(12, 4) NOT NULL DEFAULT 0, feeling mood DEFAULT 'calm', note text COLLATE "C",
            created timestamptz NOT NULL DEFAULT now(), tags text[], twice numeric GENERATED ALWAYS AS (balance * 2) STORED,
            CONSTRAINT email_shape CHECK (email LIKE '%@%' OR email = 'a''b'), CONSTRAINT one_email UNIQUE (email));
        CREATE TABLE sales.deal (
            id serial PRIMARY KEY, customer bigint NOT NULL, stage sales.stage NOT NULL DEFAULT 'lead', closed date,
            CONSTRAINT deal_customer FOREIGN KEY (customer) REFERENCES public."Customer" (id) ON DELETE CASCADE);
        CREATE INDEX deal_open ON sales.deal USING btree (customer DESC, (id % 2)) WHERE closed IS NULL;
        CREATE TABLE public.line (a int, b int, qty int NOT NULL DEFAULT 1, PRIMARY KEY (a, b));
        CREATE TABLE public.part (line_a int, line_b int, label text NOT NULL,
            CONSTRAINT part_line FOREIGN KEY (line_a, line_b) REFERENCES public.line (a, b) MATCH FULL DEFERRABLE);
        CREATE TABLE public.reading (at timestamptz NOT NULL, value real) PARTITION BY RANGE (at);
        CREATE VIEW public.b_names AS SELECT id, email FROM public."Customer" WHERE balance > 0;
        CREATE VIEW public.a_names AS SELECT email FROM public.b_names;
        CREATE MATERIALIZED VIEW sales.totals AS SELECT customer, count(*) AS deals FROM sales.deal GROUP BY customer;
        CREATE UNIQUE INDEX totals_customer ON sales.totals (customer);
        """

    func testIdenticalDatabasesShowNoDifference() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        try await run(Self.sourceSQL, on: Self.target)
        // Definitions must not depend on what a name happens to be short for.
        _ = try await admin.execute("ALTER DATABASE \(Self.target) SET search_path = sales, public")
        databases[Self.target] = try await connect(Self.target)
        let comparison = try await compare()
        XCTAssertEqual(comparison.objects.map { "\($0.id) \($0.items)" }, [])
        XCTAssertEqual(comparison.identicalCount, 11)
    }

    func testScriptBuildsEverythingInAnEmptyDatabase() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        try await run(script, on: Self.target)
        let left = try await compare()
        XCTAssertEqual(left.objects.map { "\($0.id) \($0.items)" }, [], script)
    }

    func testScriptBringsAnOlderDatabaseUpToDate() async throws {
        try await run(Self.sourceSQL, on: Self.source)
        try await run("""
            CREATE TYPE public.mood AS ENUM ('sad', 'happy');
            CREATE SEQUENCE public.ticket AS bigint;
            CREATE TABLE public."Customer" (
                id bigint NOT NULL, email varchar(100) DEFAULT 'x', balance integer DEFAULT 5, feeling mood,
                note text, created timestamptz DEFAULT now(), old_column text,
                CONSTRAINT "Customer_pkey" PRIMARY KEY (id), CONSTRAINT email_shape CHECK (email <> ''),
                CONSTRAINT unique_email UNIQUE (email));
            CREATE TABLE public.line (a int, b int, qty bigint, PRIMARY KEY (a, b));
            CREATE TABLE public.part (line_a int, line_b int, label text);
            CREATE INDEX old_index ON public.part (label);
            CREATE VIEW public.b_names AS SELECT id, email FROM public."Customer";
            CREATE TABLE public.leftover (id int);
            INSERT INTO public."Customer" (id, email, balance) VALUES (7, 'x@y', 3);
            """, on: Self.target)
        // A view in the way of a type change is the user's to drop.
        _ = try await databases[Self.target]!.execute("DROP VIEW public.b_names")
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        try await run(script, on: Self.target)

        let left = try await compare()
        XCTAssertEqual(Set(left.objects.map(\.name.name)), ["Customer", "part", "leftover"], script)
        XCTAssertEqual(left.objects.flatMap { $0.items.map(\.name) }.sorted(), ["old_column", "old_index"], script)
        XCTAssertTrue(left.objects.allSatisfy { $0.items.allSatisfy { $0.change == .onlyInTarget } })
        let kept = try await databases[Self.target]!.execute("SELECT email, balance::text, twice::text FROM public.\"Customer\"")
        XCTAssertEqual(kept.rows.map { $0.map(\.text) }, [["x@y", "3.0000", "6.0000"]])

        // What was commented out does what it says too.
        let removals = script.components(separatedBy: "data included:\n")[1]
            .split(separator: "\n").map { $0.dropFirst(3) }.joined(separator: "\n")
        try await run(removals, on: Self.target)
        let end = try await compare()
        XCTAssertEqual(end.objects.map { "\($0.id) \($0.items)" }, [])
    }

    func testPartitionsAndExtensionsAreLeftOut() async throws {
        try await run("""
            CREATE TABLE reading (at date NOT NULL) PARTITION BY RANGE (at);
            CREATE INDEX reading_at ON reading (at);
            CREATE TABLE reading_2026 PARTITION OF reading FOR VALUES FROM ('2026-01-01') TO ('2027-01-01');
            CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
            """, on: Self.source)
        let description = try await describe(Self.source)
        XCTAssertEqual(description.tables.map(\.name.name), ["reading"])
        XCTAssertEqual(description.tables[0].indexes.map(\.body), ["USING btree (at)"])
        XCTAssertEqual(description.tables[0].options, [.init(.partitioning, "RANGE (at)")])
    }

    func testViewThatLosesAColumnAndKeysThatChangeTogether() async throws {
        try await run("""
            CREATE TABLE line (a int, b int, c int, PRIMARY KEY (a, b, c));
            CREATE TABLE part (a int, b int, c int, CONSTRAINT part_line FOREIGN KEY (a, b, c) REFERENCES line (a, b, c));
            CREATE VIEW fewer AS SELECT a FROM line;
            CREATE VIEW more AS SELECT a, b, c FROM line;
            """, on: Self.source)
        try await run("""
            CREATE TABLE line (a int, b int, c int NOT NULL, PRIMARY KEY (a, b));
            CREATE TABLE part (a int, b int, c int, CONSTRAINT part_line FOREIGN KEY (a, b) REFERENCES line (a, b));
            CREATE VIEW fewer AS SELECT a, b FROM line;
            CREATE VIEW more AS SELECT a, b FROM line;
            """, on: Self.target)
        let script = SchemaSyncScript.text(for: try await compare(), sourceName: "a", targetName: "b")
        XCTAssertTrue(script.contains("CREATE OR REPLACE VIEW public.more") || script.contains("CREATE OR REPLACE VIEW \"public\".\"more\""), script)
        try await run(script, on: Self.target)
        let left = try await compare()
        XCTAssertEqual(left.objects.map { "\($0.id) \($0.items)" }, [], script)
    }
}
