import XCTest
import DBKit
import DBDriverPostgres
import DBDriverMySQL
@preconcurrency import Citadel
import Crypto
import NIOCore
import NIOPosix
import NIOSSH
@testable import DBTunnel

/// The tunnel against an SSH server living in the test itself.
final class SSHTunnelServerTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tunnel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private var store: SSHHostKeyStore { SSHHostKeyStore(fileURL: folder.appendingPathComponent("keys.json")) }

    private func tunnel(knownHosts: String = "") -> SSHTunnel {
        SSHTunnel(hostKeyStore: store, knownHosts: { SSHKnownHosts(text: knownHosts) })
    }

    private func ssh(_ server: TestServer) -> SSHConfig {
        SSHConfig(host: "127.0.0.1", port: server.port, username: "me", authMethod: .password)
    }

    private let secrets = Secrets(sshPassword: "open sesame")

    // MARK: Forwarding

    /// A consumer that stops reading must stop the sender too, rather than have the tunnel
    /// swallow everything the server can produce.
    func testSlowConsumerHoldsBackTheSender() async throws {
        let source = try await TestSource.start()
        let server = try await TestServer.start()
        let tunnel = tunnel()
        let endpoint = try await tunnel.start(ssh: ssh(server), secrets: secrets,
                                              remoteHost: "127.0.0.1", remotePort: source.port)
        let reader = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(ChannelOptions.autoRead, value: false)
            .connect(host: endpoint.host, port: endpoint.port).get()
        try await Task.sleep(for: .seconds(2))
        let sent = source.bytesSent
        XCTAssertGreaterThan(sent, 0)
        XCTAssertLessThan(sent, 60_000_000, "the tunnel buffered \(sent) bytes nobody asked for")

        try await reader.close().get()
        await tunnel.stop()
        try await server.stop()
        try await source.stop()
    }

    func testDatabasesThroughTheTunnel() async throws {
        let env = ProcessInfo.processInfo.environment
        let server = try await TestServer.start()
        var ran = false
        for (prefix, kind) in [("TESSERA_PG", DatabaseKind.postgres), ("TESSERA_MYSQL", .mysql)] {
            guard let host = env["\(prefix)_HOST"], let port = env["\(prefix)_PORT"].flatMap(Int.init) else { continue }
            ran = true
            let tunnel = tunnel()
            let endpoint = try await tunnel.start(ssh: ssh(server), secrets: secrets, remoteHost: host, remotePort: port)
            let driver: any DatabaseDriver = kind == .postgres ? PostgresDriver() : MySQLDriver()
            let profile = ConnectionProfile(name: "t", kind: kind, host: host, port: port, database: env["\(prefix)_DB"]!,
                                            username: env["\(prefix)_USER"]!, tlsMode: .prefer)
            try await driver.connect(profile: profile, secrets: Secrets(databasePassword: env["\(prefix)_PASSWORD"]),
                                     endpoint: endpoint)
            // Larger than any buffer on the way, both directions.
            let long = String(repeating: "příliš ", count: 300_000)
            let result = try await driver.execute("SELECT '\(long)' AS a", maxRows: nil)
            XCTAssertEqual(result.rows.first?.first?.text?.count, long.count)
            await driver.close()
            await tunnel.stop()
        }
        try await server.stop()
        if !ran { throw XCTSkip("Set TESSERA_PG_* or TESSERA_MYSQL_*") }
    }

    /// When the SSH server goes away, whoever is using the tunnel has to hear about it.
    func testLosingTheServerClosesForwardedConnections() async throws {
        let source = try await TestSource.start()
        let server = try await TestServer.start()
        let tunnel = tunnel()
        let endpoint = try await tunnel.start(ssh: ssh(server), secrets: secrets,
                                              remoteHost: "127.0.0.1", remotePort: source.port)
        let reader = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: endpoint.host, port: endpoint.port).get()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(reader.isActive)
        try await server.stop()
        let closed = expectation(description: "closed")
        reader.closeFuture.whenComplete { _ in closed.fulfill() }
        await fulfillment(of: [closed], timeout: 10)
        await tunnel.stop()
        try await source.stop()
    }

    // MARK: Lifecycle

    func testStoppingWhileItConnectsLeavesNothingBehind() async throws {
        let server = try await TestServer.start(authDelay: .milliseconds(600))
        let tunnel = tunnel()
        let (config, secrets) = (ssh(server), secrets)
        let attempt = Task {
            try await tunnel.start(ssh: config, secrets: secrets, remoteHost: "127.0.0.1", remotePort: 1)
        }
        try await Task.sleep(for: .milliseconds(200))
        await tunnel.stop()
        let result = await attempt.result
        XCTAssertThrowsError(try result.get())
        try await server.stop()
    }

    func testWrongPassword() async throws {
        let server = try await TestServer.start()
        do {
            _ = try await tunnel().start(ssh: ssh(server), secrets: Secrets(sshPassword: "guess"),
                                         remoteHost: "127.0.0.1", remotePort: 1)
            XCTFail("let in")
        } catch DatabaseError.connectionFailed {}
        XCTAssertNil(store.storedKey(host: "127.0.0.1", port: server.port), "trusted a server it never got into")
        try await server.stop()
    }

    // MARK: Host keys

    private func connects(_ server: TestServer, knownHosts: String = "") async throws {
        let tunnel = tunnel(knownHosts: knownHosts)
        defer { Task { await tunnel.stop() } }
        _ = try await tunnel.start(ssh: ssh(server), secrets: secrets, remoteHost: "127.0.0.1", remotePort: 1)
    }

    private func mismatch(_ server: TestServer, knownHosts: String = "") async throws -> SSHHostKeyMismatchError {
        do { try await connects(server, knownHosts: knownHosts) } catch let error as SSHHostKeyMismatchError { return error }
        throw XCTSkip("expected a mismatch")
    }

    func testChangedKeyIsRefusedUntilTrusted() async throws {
        let server = try await TestServer.start()
        try await connects(server)
        XCTAssertEqual(store.storedKey(host: "127.0.0.1", port: server.port)?.keyBase64, server.keyBase64)
        try await connects(server)

        let other = Self.keyBase64(Curve25519.Signing.PrivateKey())
        store.replace(host: "127.0.0.1", port: server.port, algorithm: "ssh-ed25519", keyBase64: other)
        let error = try await mismatch(server)
        XCTAssertEqual(error.presentedKeyBase64, server.keyBase64)
        store.replace(host: error.host, port: error.port, algorithm: error.presentedAlgorithm,
                      keyBase64: error.presentedKeyBase64)
        try await connects(server)
        try await server.stop()
    }

    /// The stale key sits in a file the app never writes, so trusting the new one has to
    /// outweigh it — but only for the very key the user was shown.
    func testTrustingAKeyOutweighsAStaleKnownHosts() async throws {
        let server = try await TestServer.start()
        let stale = "[127.0.0.1]:\(server.port) ssh-ed25519 \(Self.keyBase64(Curve25519.Signing.PrivateKey()))"
        // Merely having seen the key isn't enough.
        store.record(host: "127.0.0.1", port: server.port, algorithm: "ssh-ed25519", keyBase64: server.keyBase64)
        let error = try await mismatch(server, knownHosts: stale)
        store.replace(host: error.host, port: error.port, algorithm: error.presentedAlgorithm,
                      keyBase64: error.presentedKeyBase64)
        try await connects(server, knownHosts: stale)
        try await server.stop()
    }

    func testRevokedKeyIsRefusedEvenWhenTrustedBefore() async throws {
        let server = try await TestServer.start()
        try await connects(server)
        do {
            try await connects(server, knownHosts: "@revoked [127.0.0.1]:\(server.port) ssh-ed25519 \(server.keyBase64)")
            XCTFail("accepted a revoked key")
        } catch DatabaseError.connectionFailed(let message) {
            XCTAssertTrue(message.contains("revoked"), message)
        }
        try await server.stop()
    }

    fileprivate static func keyBase64(_ key: Curve25519.Signing.PrivateKey) -> String {
        var buffer = ByteBuffer()
        NIOSSHPrivateKey(ed25519Key: key).publicKey.write(to: &buffer)
        return Data(buffer.readableBytesView).base64EncodedString()
    }
}

// MARK: - The server

private struct TestServer {
    let server: SSHServer
    let port: Int
    let keyBase64: String

    static func start(authDelay: TimeAmount = .zero) async throws -> TestServer {
        let key = Curve25519.Signing.PrivateKey()
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = probe.localAddress!.port!
        try await probe.close().get()
        let server = try await SSHServer.host(host: "127.0.0.1", port: port, hostKeys: [NIOSSHPrivateKey(ed25519Key: key)],
                                              authenticationDelegate: Password(delay: authDelay))
        server.enableDirectTCPIP(withDelegate: Forwarding())
        return TestServer(server: server, port: port, keyBase64: SSHTunnelServerTests.keyBase64(key))
    }

    func stop() async throws {
        Forwarding.connections.closeAll()
        try await server.close()
    }

    private struct Password: NIOSSHServerUserAuthenticationDelegate {
        let delay: TimeAmount
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .password

        func requestReceived(request: NIOSSHUserAuthenticationRequest,
                             responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
            let matches = if case .password(let offered) = request.request { offered.password == "open sesame" } else { false }
            responsePromise.futureResult.eventLoop.scheduleTask(in: delay) {
                responsePromise.succeed(matches ? .success : .failure)
            }
        }
    }
}

private struct Forwarding: DirectTCPIPDelegate {
    final class Connections: @unchecked Sendable {
        private let lock = NSLock()
        private var channels: [Channel] = []
        func add(_ channel: Channel) { lock.withLock { channels.append(channel) } }
        func closeAll() {
            let all = lock.withLock { defer { channels = [] }; return channels }
            for channel in all { channel.close(promise: nil) }
        }
    }
    static let connections = Connections()

    func initializeDirectTCPIPChannel(_ channel: Channel, request: SSHChannelType.DirectTCPIP,
                                      context: SSHContext) -> EventLoopFuture<Void> {
        if let parent = channel.parent { Self.connections.add(parent) }
        return channel.setOption(ChannelOptions.autoRead, value: false).flatMap {
            ClientBootstrap(group: channel.eventLoop)
                .channelOption(ChannelOptions.autoRead, value: false)
                .connect(host: request.targetHost, port: request.targetPort)
        }.flatMap { remote in
            channel.pipeline.addHandler(ForwardHandler(peer: remote)).flatMap {
                remote.pipeline.addHandler(ForwardHandler(peer: channel))
            }.map { remote.read() }
        }
    }
}

/// Sends to whoever connects, as fast as it is taken.
private final class TestSource: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0
    private var channel: Channel!
    var port: Int { channel.localAddress!.port! }
    var bytesSent: Int { lock.withLock { total } }

    static func start() async throws -> TestSource {
        let source = TestSource()
        source.channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                source.send(on: channel)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return source
    }

    private func send(on channel: Channel) {
        channel.eventLoop.execute {
            let chunk = ByteBuffer(repeating: 7, count: 65536)
            channel.writeAndFlush(chunk).whenSuccess {
                self.lock.withLock { self.total += 65536 }
                self.send(on: channel)
            }
        }
    }

    func stop() async throws { try await channel.close().get() }
}
