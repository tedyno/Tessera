import XCTest
@testable import DBKit

final class RestoreToolTests: XCTestCase {

    func testDetectsInputFromFileName() {
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.sql"), .plainSQL)
        XCTAssertEqual(RestoreInput.detect(fileName: "shop_2026.sql.gz"), .gzippedSQL)
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.dump"), .pgCustom)
        XCTAssertEqual(RestoreInput.detect(fileName: "SHOP.BACKUP"), .pgCustom)
    }

    func testBinaryChoice() {
        XCTAssertEqual(RestoreTool.binaryName(for: .postgres, input: .plainSQL), "psql")
        XCTAssertEqual(RestoreTool.binaryName(for: .postgres, input: .gzippedSQL), "psql")
        XCTAssertEqual(RestoreTool.binaryName(for: .postgres, input: .pgCustom), "pg_restore")
        XCTAssertEqual(RestoreTool.binaryName(for: .mysql, input: .plainSQL), "mysql")
    }

    func testContentOutranksTheName() {
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.dump", header: Data("-- Postgr".utf8)), .plainSQL)
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.sql", header: Data("PGDMP\u{1}".utf8)), .pgCustom)
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.sql", header: Data([0x1F, 0x8B, 8])), .gzippedSQL)
        XCTAssertEqual(RestoreInput.detect(fileName: "shop.dump", header: Data()), .pgCustom)
    }

    private func arguments(_ client: DumpClient, _ input: RestoreInput, _ file: String,
                           _ options: RestoreOptions = RestoreOptions()) -> [String] {
        RestoreTool.arguments(client: client,
                              connection: DumpConnection(host: "h", port: 1, user: "u", database: "shop"),
                              input: input, filePath: file, options: options)
    }

    func testPsqlPlainFileUsesDashF() {
        let args = arguments(.postgres, .plainSQL, "/tmp/a.sql")
        XCTAssertEqual(args.suffix(2), ["-f", "/tmp/a.sql"])
        for expected in ["--single-transaction", "ON_ERROR_STOP=1", "--no-psqlrc"] {
            XCTAssertTrue(args.contains(expected), expected)
        }
    }

    /// psql would otherwise roll everything back and exit with success.
    func testSingleTransactionAlwaysStopsOnError() {
        XCTAssertTrue(arguments(.postgres, .plainSQL, "/a", RestoreOptions(stopOnError: false, singleTransaction: true))
            .contains("ON_ERROR_STOP=1"))
        XCTAssertFalse(arguments(.postgres, .plainSQL, "/a", RestoreOptions(stopOnError: false, singleTransaction: false))
            .contains("ON_ERROR_STOP=1"))
    }

    func testPsqlGzippedReadsStdin() {
        let args = arguments(.postgres, .gzippedSQL, "/tmp/a.sql.gz")
        XCTAssertFalse(args.contains("-f"))               // piped in instead
        XCTAssertFalse(args.contains("/tmp/a.sql.gz"))
        XCTAssertTrue(RestoreInput.gzippedSQL.readsStandardInput)
    }

    func testPgRestoreOptions() {
        let args = arguments(.postgres, .pgCustom, "/tmp/a.dump", RestoreOptions(dropBeforeCreate: true))
        for expected in ["--clean", "--if-exists", "--exit-on-error"] { XCTAssertTrue(args.contains(expected), expected) }
        XCTAssertEqual(args.last, "/tmp/a.dump")
    }

    func testMySQLTakesDatabaseAndReadsStdin() {
        let args = arguments(.mysql, .plainSQL, "/tmp/a.sql")
        XCTAssertEqual(args.last, "shop")
        XCTAssertTrue(args.contains("--protocol=TCP"))
        XCTAssertFalse(args.contains("/tmp/a.sql"))       // fed on stdin
    }
}
