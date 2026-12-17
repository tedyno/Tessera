import XCTest
@testable import DBKit

/// The process plumbing, with scripts standing in for the database tools.
final class DumpRunnerTests: XCTestCase {
    private var folder: URL!
    private let runner = DumpRunner()
    private let connection = DumpConnection(host: "h", port: 1, user: "u", database: "db")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("dump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func script(_ body: String) throws -> String {
        let url = folder.appendingPathComponent("tool-\(UUID().uuidString)")
        try "#!/bin/sh\n[ \"$1\" = --version ] && echo 'tool 1.0' && exit 0\n\(body)\n"
            .write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    private func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix("tool-") }.sorted()
    }

    func testFailedDumpLeavesTheOldFileAlone() async throws {
        let output = folder.appendingPathComponent("shop.sql")
        try "yesterday".write(to: output, atomically: true, encoding: .utf8)
        for gzip in [false, true] {
            let outcome = await runner.dump(engine: .postgres, binaryPath: try script("echo half; echo broken >&2; exit 3"),
                                            connection: connection, options: DumpOptions(gzip: gzip), to: output)
            XCTAssertEqual(outcome, .failed(.tool("broken")))
            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "yesterday")
            XCTAssertEqual(try contents(), ["shop.sql"])
        }
        let done = await runner.dump(engine: .postgres, binaryPath: try script("echo today"),
                                     connection: connection, options: DumpOptions(), to: output)
        XCTAssertEqual(done, .succeeded)
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "today\n")
        XCTAssertEqual(try contents(), ["shop.sql"])
    }

    func testStoppingADump() async throws {
        let output = folder.appendingPathComponent("shop.sql.gz")
        let cancellation = DumpRunner.Cancellation()
        let tool = try script("echo start; exec sleep 60")
        let started = ContinuousClock.now
        let (runner, connection) = (runner, connection)
        async let outcome = runner.dump(engine: .postgres, binaryPath: tool, connection: connection,
                                        options: DumpOptions(gzip: true), to: output, cancellation: cancellation)
        try await Task.sleep(for: .milliseconds(700))
        cancellation.cancel()
        let result = await outcome
        XCTAssertEqual(result, .cancelled)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(20))
        XCTAssertEqual(try contents(), [])
    }

    func testStoppedBeforeItStarted() async throws {
        let cancellation = DumpRunner.Cancellation()
        cancellation.cancel()
        let marker = folder.appendingPathComponent("ran")
        let outcome = await runner.dump(engine: .postgres, binaryPath: try script("touch '\(marker.path)'"),
                                        connection: connection, options: DumpOptions(),
                                        to: folder.appendingPathComponent("a.sql"), cancellation: cancellation)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(try contents(), [])
    }

    func testUnwritableAndMissing() async throws {
        let nowhere = URL(fileURLWithPath: "/nonexistent/a.sql")
        let dump = await runner.dump(engine: .postgres, binaryPath: try script("echo x"), connection: connection,
                                     options: DumpOptions(), to: nowhere)
        XCTAssertEqual(dump, .failed(.cannotWrite(path: nowhere.path)))
        let restore = await runner.restore(engine: .mysql, binaryPath: try script("cat"), connection: connection,
                                           input: .plainSQL, from: nowhere, options: RestoreOptions())
        XCTAssertEqual(restore, .failed(.cannotRead(path: nowhere.path)))
        let gone = await runner.dump(engine: .postgres, binaryPath: "/nonexistent/pg_dump", connection: connection,
                                     options: DumpOptions(gzip: true), to: folder.appendingPathComponent("a.sql.gz"))
        guard case .failed(.cannotStart) = gone else { return XCTFail("\(gone)") }
        XCTAssertEqual(try contents(), [])
    }

    /// A download cut short must not import its first half and call it a success.
    func testDamagedArchiveIsNotImported() async throws {
        let output = folder.appendingPathComponent("a.sql.gz")
        _ = await runner.dump(engine: .postgres, binaryPath: try script("seq 1 200000"), connection: connection,
                              options: DumpOptions(gzip: true), to: output)
        let received = folder.appendingPathComponent("received")
        let tool = try script("cat > '\(received.path)'")
        let whole = await runner.restore(engine: .postgres, binaryPath: tool, connection: connection,
                                         input: .detect(file: output), from: output, options: RestoreOptions())
        XCTAssertEqual(whole, .succeeded)
        XCTAssertTrue(try String(contentsOf: received, encoding: .utf8).hasSuffix("\n200000\n"))
        try FileManager.default.removeItem(at: received)

        let data = try Data(contentsOf: output)
        try data.prefix(data.count / 2).write(to: output)
        let half = await runner.restore(engine: .postgres, binaryPath: tool, connection: connection,
                                        input: .detect(file: output), from: output, options: RestoreOptions())
        XCTAssertEqual(half, .failed(.damagedFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: received.path))
    }

    func testRoutinesAreLeftOutWhenTheAccountMayNotReadThem() async throws {
        let output = folder.appendingPathComponent("a.sql")
        func dump(_ body: String, _ options: DumpOptions) async throws -> (DumpRunner.Outcome, DumpRunner.Failure?) {
            await runner.dumpWithRoutinesIfAllowed(engine: .mysql, binaryPath: try script(body), connection: connection,
                                                   options: options, to: output)
        }
        let denied = "case \"$*\" in *--events*) echo denied >&2; exit 2;; esac; echo tables"
        let partly = try await dump(denied, DumpOptions(includeRoutines: true))
        XCTAssertEqual(partly.0, .succeeded)
        XCTAssertEqual(partly.1, .tool("denied"))
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "tables\n")

        let whole = try await dump("echo all", DumpOptions(includeRoutines: true))
        XCTAssertEqual(whole.0, .succeeded)
        XCTAssertNil(whole.1)
        let broken = try await dump("echo no >&2; exit 2", DumpOptions(includeRoutines: true))
        XCTAssertEqual(broken.0, .failed(.tool("no")))
        XCTAssertNil(broken.1)
    }

    func testServerThatCannotBeVerifiedIsNotContacted() async throws {
        let tunnelled = DumpConnection(host: "127.0.0.1", port: 1, serverName: "db.example", user: "u", database: "db",
                                       tls: .verifyFull)
        let output = folder.appendingPathComponent("a.sql"), marker = folder.appendingPathComponent("ran")
        let tool = try script("touch '\(marker.path)'")
        let dump = await runner.dump(engine: .mysql, binaryPath: tool, connection: tunnelled, options: DumpOptions(), to: output)
        XCTAssertEqual(dump, .failed(.cannotVerifyServer))
        let restore = await runner.restore(engine: .mysql, binaryPath: tool, connection: tunnelled, input: .plainSQL,
                                           from: output, options: RestoreOptions())
        XCTAssertEqual(restore, .failed(.cannotVerifyServer))
        XCTAssertEqual(try contents(), [])
    }
}
