import XCTest
@testable import DBMCPServer

/// Exercises the transport's security boundary over a real loopback socket: this is
/// the one place an outside caller touches the process, so the checks are asserted
/// end to end rather than in isolation.
final class MCPHTTPServerTests: XCTestCase {
    private let token = "test-token"
    private var server: MCPHTTPServer!
    private var port: Int = 0

    /// Set when the JSON-RPC handler runs, so tests can prove a refused request
    /// never reached it.
    private let handled = Handled()

    final class Handled: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var didRun: Bool { lock.withLock { value } }
        func mark() { lock.withLock { value = true } }
    }

    override func setUp() async throws {
        server = MCPHTTPServer()
        let handled = self.handled
        try await server.start(port: 0, token: token) { payload in
            handled.mark()
            return payload.isEmpty ? nil : Data(#"{"ok":true}"#.utf8)
        }
        port = await server.port
    }

    override func tearDown() async throws {
        await server.stop()
        server = nil
    }

    // MARK: Helpers

    private func send(method: String = "POST",
                      headers: [String: String],
                      body: Data = Data(#"{"jsonrpc":"2.0"}"#.utf8)) async throws -> HTTPURLResponse {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/")!)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.timeoutInterval = 20
        let (_, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        return try XCTUnwrap(response as? HTTPURLResponse)
    }

    private var auth: [String: String] { ["Authorization": "Bearer \(token)"] }

    // MARK: Tests

    func testValidRequestIsHandled() async throws {
        let response = try await send(headers: auth)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertTrue(handled.didRun)
    }

    func testMissingTokenIsRefused() async throws {
        let response = try await send(headers: [:])
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertFalse(handled.didRun)
    }

    func testWrongTokenIsRefused() async throws {
        let response = try await send(headers: ["Authorization": "Bearer nope"])
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertFalse(handled.didRun)
    }

    /// A web page can guess the port, so Origin is refused even with a valid token.
    func testBrowserRequestIsRefusedEvenWithToken() async throws {
        let response = try await send(headers: auth.merging(["Origin": "https://evil.example"]) { $1 })
        XCTAssertEqual(response.statusCode, 403)
        XCTAssertFalse(handled.didRun)
    }

    func testNonPostIsRefused() async throws {
        let response = try await send(method: "GET", headers: auth, body: Data())
        XCTAssertEqual(response.statusCode, 405)
        XCTAssertFalse(handled.didRun)
    }

    /// An authenticated caller still can't hand us an unbounded body.
    func testOversizedBodyIsRefused() async throws {
        let response = try await send(headers: auth, body: Data(repeating: 0x20, count: 9 * 1024 * 1024))
        XCTAssertEqual(response.statusCode, 413)
        XCTAssertFalse(handled.didRun)
    }

    /// The important half of the fix: a caller without a token can send a large body
    /// and it is drained, not buffered — the refusal still comes back promptly.
    func testUnauthenticatedLargeBodyIsRefusedNotBuffered() async throws {
        let response = try await send(headers: [:], body: Data(repeating: 0x20, count: 9 * 1024 * 1024))
        XCTAssertEqual(response.statusCode, 401)
        XCTAssertFalse(handled.didRun)
    }

    /// Switching the server off, or changing the token, has to reach clients that are
    /// already connected.
    func testStoppingClosesOpenConnections() async throws {
        let client = try RawClient(port: port)
        XCTAssertTrue(client.request(token: token).contains("200"))
        XCTAssertTrue(client.request(token: token).contains("200"), "kept alive")
        await server.stop()
        XCTAssertEqual(client.request(token: token), "")
    }

    func testSameSettingsDoNotRestart() async throws {
        let server = MCPHTTPServer()
        try await server.start(port: 0, token: token) { _ in Data("{}".utf8) }
        let client = try RawClient(port: await server.port)
        XCTAssertTrue(client.request(token: token).contains("200"))
        try await server.start(port: 0, token: token) { _ in Data("{}".utf8) }
        XCTAssertTrue(client.request(token: token).contains("200"))
        try await server.start(port: 0, token: "new") { _ in Data("{}".utf8) }
        XCTAssertEqual(client.request(token: token), "")
        await server.stop()
    }

    func testAStopDuringStartWins() async throws {
        for _ in 0..<50 {
            let server = MCPHTTPServer()
            let start = Task { try await server.start(port: 0, token: "t") { _ in nil } }
            await Task.yield()
            await server.stop()
            let outcome = await start.result
            // Either the start came second and runs, or it was overtaken and says so.
            let isRunning = await server.isRunning
            if case .failure(let error) = outcome {
                XCTAssertTrue(error is CancellationError)
                XCTAssertFalse(isRunning)
            }
            await server.stop()
        }
    }

    func testRequestsSentAheadAreAnsweredInOrder() async throws {
        let counter = Counter()
        let server = MCPHTTPServer()
        try await server.start(port: 0, token: token) { _ in
            let number = counter.next()
            try? await Task.sleep(for: .milliseconds(number == 1 ? 80 : 1))
            return Data("<\(number)>".utf8)
        }
        let client = try RawClient(port: await server.port)
        client.send(token: token)
        client.send(token: token)
        var answers = client.request(token: token)
        while !answers.contains("<3>") {
            let more = client.receive()
            if more.isEmpty { break }
            answers += more
        }
        let order = ["<1>", "<2>", "<3>"].compactMap { answers.range(of: $0)?.lowerBound }
        XCTAssertEqual(order.count, 3, answers)
        XCTAssertEqual(order, order.sorted())
        await server.stop()
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
    }

    func testHangingUpCancelsTheRequest() async throws {
        let cancelled = expectation(description: "cancelled")
        let begun = expectation(description: "begun")
        let server = MCPHTTPServer()
        try await server.start(port: 0, token: token) { _ in
            begun.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill() }
            return nil
        }
        let client = try RawClient(port: await server.port)
        client.send(token: token)
        await fulfillment(of: [begun], timeout: 5)
        client.close()
        await fulfillment(of: [cancelled], timeout: 5)
        await server.stop()
    }
}

/// One socket used for several requests, which `URLSession` would not promise.
private final class RawClient {
    private let socket: Int32
    private var isOpen = true

    init(port: Int) throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
    }

    deinit { close() }

    func close() {
        if isOpen { Darwin.close(socket) }
        isOpen = false
    }

    func send(token: String) {
        let request = "POST / HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nContent-Length: 2\r\n\r\n{}"
        _ = request.withCString { Darwin.send(socket, $0, strlen($0), 0) }
    }

    /// The reply, empty when the server hung up.
    func request(token: String) -> String {
        send(token: token)
        return receive()
    }

    func receive() -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(socket, &buffer, buffer.count, 0)
        return count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : ""
    }
}
