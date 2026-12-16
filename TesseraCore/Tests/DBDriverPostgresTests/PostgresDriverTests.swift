import XCTest
import DBKit
@testable import DBDriverPostgres

/// Integration tests against a live PostgreSQL instance. Skipped unless the
/// environment provides connection info, so the suite stays green offline.
///
/// Set: TESSERA_PG_HOST, TESSERA_PG_PORT, TESSERA_PG_USER, TESSERA_PG_PASSWORD,
/// TESSERA_PG_DB
final class PostgresDriverTests: XCTestCase {

    private func makeProfileOrSkip() throws -> (ConnectionProfile, Secrets, NetworkEndpoint) {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["TESSERA_PG_HOST"],
              let user = env["TESSERA_PG_USER"],
              let db = env["TESSERA_PG_DB"] else {
            throw XCTSkip("Set TESSERA_PG_* env vars to run Postgres integration tests")
        }
        let port = Int(env["TESSERA_PG_PORT"] ?? "5432") ?? 5432
        let profile = ConnectionProfile(
            name: "test", kind: .postgres, host: host, port: port,
            database: db, username: user, tlsMode: .disable
        )
        let secrets = Secrets(databasePassword: env["TESSERA_PG_PASSWORD"])
        let endpoint = NetworkEndpoint(host: host, port: port)
        return (profile, secrets, endpoint)
    }

    func testConnectAndQueryTypes() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        let result = try await driver.execute("""
            SELECT 42::int8 AS n, 'hello'::text AS s, true AS b,
                   3.14::numeric AS pi, NULL::text AS nothing
            """)

        XCTAssertEqual(result.columns.map(\.name), ["n", "s", "b", "pi", "nothing"])
        XCTAssertEqual(result.rows.count, 1)

        let row = result.rows[0]
        XCTAssertEqual(row[0].text, "42")
        XCTAssertEqual(row[1].text, "hello")
        XCTAssertEqual(row[2].text, "true")
        XCTAssertEqual(row[3].text, "3.14")
        XCTAssertTrue(row[4].isNull)
    }

    func testFetchSchema() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        _ = try await driver.execute("CREATE SCHEMA IF NOT EXISTS public")
        _ = try await driver.execute("DROP TABLE IF EXISTS schema_probe")
        _ = try await driver.execute("""
            CREATE TABLE schema_probe (id bigint PRIMARY KEY, label text NOT NULL, note text)
            """)
        defer { Task { _ = try? await driver.execute("DROP TABLE IF EXISTS schema_probe") } }
        _ = try await driver.execute("""
            INSERT INTO schema_probe SELECT g, 'row' FROM generate_series(1, 3) AS g
            """)
        _ = try await driver.execute("ANALYZE schema_probe")

        let tree = try await driver.fetchSchema()
        let publicSchema = tree.schemas.first { $0.name == "public" }
        XCTAssertNotNil(publicSchema)
        let probe = publicSchema?.tables.first { $0.name == "schema_probe" }
        XCTAssertNotNil(probe)
        XCTAssertEqual(probe?.columns.map(\.name), ["id", "label", "note"])
        XCTAssertEqual(probe?.columns.first { $0.name == "id" }?.isPrimaryKey, true)
        XCTAssertEqual(probe?.columns.first { $0.name == "label" }?.isNullable, false)
        XCTAssertEqual(probe?.approximateRowCount, 3)
    }

    func testForeignKeysAndIndexes() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        let tree = try await driver.fetchSchema()
        let orders = tree.schemas.first { $0.name == "public" }?.tables.first { $0.name == "orders" }
        XCTAssertNotNil(orders, "seed the orders table before running")
        XCTAssertEqual(orders?.columns.first { $0.name == "id" }?.isPrimaryKey, true)
        XCTAssertEqual(orders?.columns.first { $0.name == "customer_id" }?.isForeignKey, true)
        XCTAssertFalse(orders?.indexes.isEmpty ?? true) // at least the primary-key index
    }

    func testLargeResultSet() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        let result = try await driver.execute("SELECT g FROM generate_series(1, 100000) AS g")
        XCTAssertEqual(result.rows.count, 100_000)
        XCTAssertEqual(result.rows.first?.first?.text, "1")
        XCTAssertEqual(result.rows.last?.first?.text, "100000")
    }

    func testMultipleRows() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        let result = try await driver.execute("SELECT g AS id FROM generate_series(1, 5) AS g")
        XCTAssertEqual(result.rows.count, 5)
        XCTAssertEqual(result.rows.map { $0[0].text }, ["1", "2", "3", "4", "5"])
    }

    /// Types without a PostgresNIO decoder arrive in binary format. Each value
    /// must render exactly as the type's output function does: `format('%s')`
    /// calls it, unlike `::text`, which for `inet` always appends the mask.
    func testBinaryTypesMatchServerText() async throws {
        let (profile, secrets, endpoint) = try makeProfileOrSkip()
        let driver = PostgresDriver()
        try await driver.connect(profile: profile, secrets: secrets, endpoint: endpoint)
        defer { Task { await driver.close() } }

        _ = try await driver.execute("DROP TYPE IF EXISTS pg_bin_mood, pg_bin_pair")
        _ = try await driver.execute("CREATE TYPE pg_bin_mood AS ENUM ('ok', 'sad day')")
        _ = try await driver.execute("CREATE TYPE pg_bin_pair AS (a int, b text)")
        defer { Task { _ = try? await driver.execute("DROP TYPE IF EXISTS pg_bin_mood, pg_bin_pair") } }

        let sameAsText = [
            // Arrays
            "'{1,2,NULL}'::int4[]", "'{{1,2},{3,4}}'::int8[]", "'[0:1]={5,6}'::int2[]",
            "'{}'::text[]", #"ARRAY['a', 'b c', '', 'NULL', 'x"y', 'back\slash', '{}']"#,
            "ARRAY[true, false]", "ARRAY['a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid]",
            #"ARRAY['{"a": 1}'::jsonb]"#, "ARRAY['1.2.3.4'::inet, NULL]",
            "ARRAY['(1,1),(0,0)'::box, '(2,2),(1,1)'::box]",
            "ARRAY['ok', 'sad day']::pg_bin_mood[]", "ARRAY[ROW(1, 'x y')::pg_bin_pair]",
            "'{x,y}'::name[]", "'1 2 3'::int2vector", "'1 2'::oidvector", "4294967295::oid",
            // Network
            "'172.19.0.1'::inet", "'10.0.0.1/8'::inet", "'10.0.0.0/8'::cidr",
            "'192.168.1.5/32'::cidr", "'::1'::inet", "'::'::inet", "'1::'::inet",
            "'2001:db8::1/64'::inet", "'::ffff:1.2.3.4'::inet", "'::1.2.3.4'::inet",
            "'2001:db8:0:0:1:0:0:1'::inet", "'fe80::1:0:0:1'::inet", "'2001:db8::/32'::cidr",
            "'08:00:2b:01:02:03'::macaddr", "'08:00:2b:01:02:03:04:05'::macaddr8",
            // System
            "'16/B374D848'::pg_lsn", "'0/0'::pg_lsn", "'42'::xid", "'42'::xid8",
            "'(3,7)'::tid", "'7'::cid",
            // Bits
            "B'1010'::bit(4)", "B'101'::varbit", "B'1011001110'::varbit", "B''::varbit",
            // Geometry
            "'(1,2)'::point", "'(1.5,-2.25)'::point", "'[(0,0),(1,1)]'::lseg",
            "'(1,1),(0,0)'::box", "'((0,0),(1,1),(2,0))'::path", "'[(0,0),(1,1)]'::path",
            "'((0,0),(1,1),(1,0))'::polygon", "'<(1,2),3>'::circle", "'{1,-1,0}'::line",
            // Ranges
            "int4range(1, 5)", "'[1,5]'::int4range", "'empty'::int4range", "'(,5)'::int8range",
            "'[3,)'::int8range", "numrange(1.5, 2.5)", "'{[1,3),[5,7)}'::int4multirange",
            "'{}'::int4multirange",
            // Text search, json path, composites, enums
            "'a fat cat sat on a mat'::tsvector", "setweight(to_tsvector('simple', 'cat fat cat'), 'A')",
            #"$$'it''s' 'a\\b'$$::tsvector"#, "'$.a[*] ? (@ > 1)'::jsonpath",
            "ROW(1, 'a b', NULL, 'x')", #"ROW('', 'q"t', '(p)')"#, "ROW(1, 'x y')::pg_bin_pair",
            "'sad day'::pg_bin_mood",
        ]
        for expression in sameAsText {
            let result = try await driver.execute("SELECT \(expression) AS v, format('%s', \(expression)) AS t")
            XCTAssertEqual(result.rows[0][0].text, result.rows[0][1].text, expression)
        }

        let differing: [(String, String)] = [
            // OID aliases show the OID; the name needs a lookup.
            ("'pg_class'::regclass", "1259"),
            ("'int4'::regtype", "23"),
            // money ignores lc_monetary.
            ("12.5::money", "12.50"),
            ("'-0.01'::money", "-0.01"),
        ]
        for (expression, expected) in differing {
            let result = try await driver.execute("SELECT \(expression)")
            XCTAssertEqual(result.rows[0][0].text, expected, expression)
        }
    }
}
