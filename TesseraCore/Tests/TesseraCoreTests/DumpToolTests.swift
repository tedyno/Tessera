import XCTest
@testable import DBKit

final class DumpToolTests: XCTestCase {

    func testBinaryNames() {
        XCTAssertEqual(DumpTool.binaryName(for: .postgres), "pg_dump")
        XCTAssertEqual(DumpTool.binaryName(for: .mysql), "mysqldump")
    }

    func testMajorVersionParsing() {
        XCTAssertEqual(DumpTool.majorVersion("pg_dump (PostgreSQL) 16.2"), 16)
        XCTAssertEqual(DumpTool.majorVersion("mysqldump  Ver 8.0.35 for macos13.0 on arm64"), 8)
        XCTAssertEqual(DumpTool.majorVersion("15.4"), 15)
        XCTAssertNil(DumpTool.majorVersion("no digits here"))
    }

    func testEndpointPrefersLiveSession() {
        let profile = ConnectionProfile(name: "p", kind: .mysql, host: "db.example", port: 3306,
                                        database: "shop", username: "u")
        let live = NetworkEndpoint(host: "127.0.0.1", port: 54321)
        XCTAssertEqual(DumpTool.endpoint(for: profile, live: live), live)
        XCTAssertEqual(DumpTool.endpoint(for: profile, live: nil),
                       NetworkEndpoint(host: "db.example", port: 3306))
    }

    func testTunnelledEndpointNeverFallsBackToProfileHost() {
        let ssh = SSHConfig(host: "bastion", username: "me", authMethod: .password)
        let profile = ConnectionProfile(name: "p", kind: .mysql, host: "127.0.0.1", port: 3306,
                                        database: "shop", username: "u", ssh: ssh)
        XCTAssertNil(DumpTool.endpoint(for: profile, live: nil))
        let live = NetworkEndpoint(host: "127.0.0.1", port: 54321)
        XCTAssertEqual(DumpTool.endpoint(for: profile, live: live), live)
    }

    private func connection(_ database: String = "db", tls: TLSMode = .prefer) -> DumpConnection {
        DumpConnection(host: "h", port: 5432, user: "u", database: database, password: "secret", tls: tls)
    }

    private func arguments(_ client: DumpClient, _ options: DumpOptions) -> [String] {
        DumpTool.arguments(client: client, connection: connection(), options: options)
    }

    func testPasswordGoesToEnvironmentNotArgs() {
        for (client, key) in [(DumpClient.postgres, "PGPASSWORD"), (.mysql, "MYSQL_PWD"), (.mariadb, "MYSQL_PWD")] {
            XCTAssertEqual(DumpTool.environment(client: client, connection: connection())[key], "secret")
            var open = connection()
            open.password = ""
            XCTAssertNil(DumpTool.environment(client: client, connection: open)[key])
            XCTAssertFalse(arguments(client, DumpOptions()).contains { $0.contains("secret") })
        }
    }

    func testPostgresWholeDatabase() {
        XCTAssertEqual(arguments(.postgres, DumpOptions()),
                       ["--host=h", "--port=5432", "--username=u", "--no-password", "--no-owner", "--format=plain", "db"])
    }

    func testPostgresOptions() {
        let args = arguments(.postgres, DumpOptions(schemas: ["public"], includeStructure: true, includeData: false,
                                                    dropBeforeCreate: true, dropIfExists: true, createDatabase: true,
                                                    useInsertStatements: true))
        for expected in ["--schema-only", "--schema=\"public\"", "--clean", "--if-exists", "--create", "--inserts"] {
            XCTAssertTrue(args.contains(expected), expected)
        }
        XCTAssertTrue(arguments(.postgres, DumpOptions(format: .custom)).contains("--format=custom"))
    }

    func testPostgresRefusesToDropWithDataOnly() {
        let args = arguments(.postgres, DumpOptions(includeStructure: false, dropBeforeCreate: true, dropIfExists: true))
        XCTAssertTrue(args.contains("--data-only"))
        XCTAssertFalse(args.contains("--clean"))
        XCTAssertFalse(args.contains("--if-exists"))
    }

    func testPostgresNamesAreTakenLiterally() {
        func tables(_ tables: [String], in schemas: [String]) -> [String] {
            arguments(.postgres, DumpOptions(schemas: schemas, tables: tables)).filter { $0.hasPrefix("--table=") }
        }
        XCTAssertEqual(tables(["Orders"], in: ["public"]), ["--table=\"public\".\"Orders\""])
        XCTAssertEqual(tables(["public.v1.0"], in: ["public"]), ["--table=\"public\".\"v1.0\""])
        XCTAssertEqual(tables(["other.a\"b"], in: ["public"]), ["--table=\"other\".\"a\"\"b\""])
        XCTAssertEqual(tables(["log_*"], in: []), ["--table=\"log_\"*"])
    }

    func testTLSFollowsTheProfile() {
        func environment(_ mode: TLSMode) -> [String: String] {
            DumpTool.environment(client: .postgres, connection: connection(tls: mode))
        }
        XCTAssertEqual(environment(.disable)["PGSSLMODE"], "disable")
        XCTAssertNil(environment(.require)["PGSSLROOTCERT"])
        XCTAssertEqual(environment(.verifyFull)["PGSSLMODE"], "verify-full")
        XCTAssertNotNil(environment(.verifyFull)["PGSSLROOTCERT"])
        func flags(_ client: DumpClient, _ mode: TLSMode) -> [String] {
            DumpTool.arguments(client: client, connection: connection(tls: mode), options: DumpOptions())
                .filter { $0.contains("ssl") }
        }
        XCTAssertEqual(flags(.mysql, .require), ["--ssl-mode=REQUIRED"])
        XCTAssertEqual(flags(.mysql, .verifyFull), ["--ssl-mode=VERIFY_IDENTITY", "--ssl-ca=/etc/ssl/cert.pem"])
        XCTAssertEqual(flags(.mariadb, .disable), ["--skip-ssl"])
        XCTAssertEqual(flags(.mariadb, .verifyCA),
                       ["--ssl", "--ssl-verify-server-cert", "--ssl-ca=/etc/ssl/cert.pem"])
    }

    /// Through a tunnel the certificate still names the server, not 127.0.0.1.
    func testPostgresTunnelChecksTheServersName() {
        let tunnelled = DumpConnection(host: "127.0.0.1", port: 50000, serverName: "db.example",
                                       user: "u", database: "db", tls: .verifyFull)
        XCTAssertEqual(DumpTool.environment(client: .postgres, connection: tunnelled)["PGHOSTADDR"], "127.0.0.1")
        XCTAssertTrue(DumpTool.arguments(client: .postgres, connection: tunnelled, options: DumpOptions())
            .contains("--host=db.example"))
        XCTAssertNil(DumpTool.environment(client: .postgres, connection: connection())["PGHOSTADDR"])
    }

    func testClientIsToldApartByItsVersion() {
        XCTAssertEqual(DumpClient(engine: .mysql, version: "mysqldump  Ver 10.19 Distrib 10.6.12-MariaDB"), .mariadb)
        XCTAssertEqual(DumpClient(engine: .mariadb, version: "mysqldump  Ver 8.0.35 for macos13"), .mysql)
        XCTAssertEqual(DumpClient(engine: .mariadb, version: nil), .mariadb)
        XCTAssertEqual(DumpClient(engine: .postgres, version: "pg_dump (PostgreSQL) 16.2"), .postgres)
    }

    func testMySQLDropsOnlyWhenAsked() {
        XCTAssertTrue(arguments(.mysql, DumpOptions()).contains("--skip-add-drop-table"))
        let dropping = arguments(.mysql, DumpOptions(dropBeforeCreate: true))
        XCTAssertTrue(dropping.contains("--add-drop-table"))
        XCTAssertFalse(dropping.contains("--skip-add-drop-table"))
    }

    func testMySQLNeitherLocksNorUsesTheSocket() {
        for client in [DumpClient.mysql, .mariadb] {
            let args = arguments(client, DumpOptions())
            XCTAssertTrue(args.contains("--protocol=TCP"))
            XCTAssertTrue(args.contains("--single-transaction"))
        }
        XCTAssertFalse(arguments(.mariadb, DumpOptions()).contains("--set-gtid-purged=OFF"))
    }

    func testMySQLOptions() {
        let args = arguments(.mysql, DumpOptions(includeStructure: false, includeData: true, useInsertStatements: true))
        for expected in ["--no-create-info", "--complete-insert", "--skip-extended-insert"] {
            XCTAssertTrue(args.contains(expected), expected)
        }
        XCTAssertEqual(args.last, "db")
    }

    func testMySQLScope() {
        let tables = arguments(.mysql, DumpOptions(tables: ["orders"], includeRoutines: true))
        XCTAssertEqual(tables.suffix(2), ["db", "orders"])
        XCTAssertFalse(tables.contains("--routines"))
        XCTAssertEqual(arguments(.mysql, DumpOptions(createDatabase: true)).suffix(2), ["--databases", "db"])
        XCTAssertTrue(arguments(.mysql, DumpOptions(includeRoutines: true)).contains("--routines"))
        XCTAssertFalse(arguments(.mysql, DumpOptions()).contains("--routines"))
    }

    /// The MySQL clients would look for 127.0.0.1 in the certificate.
    func testTunnelledServerThatCannotBeVerified() {
        func can(_ client: DumpClient, _ tls: TLSMode, serverName: String? = "db.example") -> Bool {
            DumpTool.canVerify(client: client, connection: DumpConnection(
                host: "127.0.0.1", port: 50000, serverName: serverName, user: "u", database: "db", tls: tls))
        }
        XCTAssertFalse(can(.mysql, .verifyFull))
        XCTAssertFalse(can(.mariadb, .verifyFull))
        XCTAssertFalse(can(.mariadb, .verifyCA))
        XCTAssertTrue(can(.mysql, .verifyCA))
        XCTAssertTrue(can(.mariadb, .require))
        XCTAssertTrue(can(.postgres, .verifyFull))
        XCTAssertTrue(can(.mysql, .verifyFull, serverName: nil))
    }
}
