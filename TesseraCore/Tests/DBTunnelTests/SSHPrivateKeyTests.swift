import XCTest
import DBKit
import Crypto
import NIOCore
import NIOPosix
import NIOSSH
@testable import DBTunnel

/// Keys made by the system's own `ssh-keygen`, so nothing secret sits in the repository.
final class SSHPrivateKeyTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        // Short: the path ends up in sshd's configuration.
        folder = URL(fileURLWithPath: "/tmp/tessera-ssh-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    private func publicHalf(_ name: String) throws -> String {
        let text = try String(contentsOfFile: path(name) + ".pub", encoding: .utf8)
        return String(text.split(separator: " ")[1])
    }

    private func blob(_ key: NIOSSHPrivateKey) -> String {
        var buffer = ByteBuffer(string: "before")
        buffer.moveReaderIndex(forwardBy: 6)
        let written = key.publicKey.write(to: &buffer)
        XCTAssertEqual(written, buffer.readableBytes, "the length that goes in front of the key")
        return Data(buffer.readableBytesView).base64EncodedString()
    }

    private let kinds: [(String, [String])] = [
        ("ed25519", ["-t", "ed25519"]), ("rsa", ["-t", "rsa", "-b", "2048"]), ("rsa3", ["-t", "rsa", "-b", "3072"]),
        ("p256", ["-t", "ecdsa", "-b", "256"]), ("p384", ["-t", "ecdsa", "-b", "384"]), ("p521", ["-t", "ecdsa", "-b", "521"]),
        ("rsa-pem", ["-t", "rsa", "-b", "2048", "-m", "PEM"]), ("rsa-pkcs8", ["-t", "rsa", "-b", "2048", "-m", "PKCS8"]),
        ("ec-pem", ["-t", "ecdsa", "-b", "384", "-m", "PEM"]), ("ec-pkcs8", ["-t", "ecdsa", "-b", "256", "-m", "PKCS8"]),
    ]

    private func generate(_ name: String, arguments: [String], passphrase: String = "") throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-N", passphrase, "-C", "a comment", "-f", path(name)] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, name)
        return try String(contentsOfFile: path(name), encoding: .utf8)
    }

    func testEveryKindOfKey() throws {
        for (name, arguments) in kinds {
            let text = try generate(name, arguments: arguments)
            let key = try SSHPrivateKey(text: text, passphrase: nil)
            for offer in key.offers { XCTAssertEqual(blob(offer), try publicHalf(name), name) }
            // Copied through Windows, or with a passphrase it doesn't need.
            let windows = "\n" + text.replacingOccurrences(of: "\n", with: "\r\n")
            XCTAssertEqual(blob(try SSHPrivateKey(text: windows, passphrase: "spare").offers[0]), try publicHalf(name), name)
        }
    }

    func testEncryptedKeys() throws {
        // `Process` hands arguments over decomposed, so that is what the keys are made with.
        let passphrase = "žluťoučký kůň".decomposedStringWithCanonicalMapping
        let encrypted = [("ed25519", ["-t", "ed25519"]), ("cbc", ["-t", "ed25519", "-Z", "aes256-cbc"]),
                         ("aes128", ["-t", "ed25519", "-Z", "aes128-ctr", "-a", "3"]),
                         ("p256", ["-t", "ecdsa"]), ("rsa", ["-t", "rsa", "-b", "2048"]),
                         ("rsa-pem", ["-t", "rsa", "-b", "2048", "-m", "PEM"])]
        for (name, arguments) in encrypted {
            let text = try generate(name, arguments: arguments, passphrase: passphrase)
            XCTAssertEqual(blob(try SSHPrivateKey(text: text, passphrase: passphrase).offers[0]), try publicHalf(name), name)
            XCTAssertEqual(failure(text, passphrase: "guess"), .wrongPassphrase, name)
            XCTAssertEqual(failure(text), .needsPassphrase, name)
            XCTAssertEqual(failure(text, passphrase: ""), .needsPassphrase, name)
        }
    }

    private func failure(_ text: String, passphrase: String? = nil) -> SSHKeyFileError? {
        do { _ = try SSHPrivateKey(text: text, passphrase: passphrase) } catch { return error }
        return nil
    }

    func testFilesThatAreNoUse() throws {
        _ = try generate("key", arguments: ["-t", "ed25519"])
        XCTAssertEqual(failure(try String(contentsOfFile: path("key") + ".pub", encoding: .utf8)), .publicKey)
        XCTAssertEqual(failure("PuTTY-User-Key-File-3: ssh-ed25519\nEncryption: none"), .putty)
        XCTAssertEqual(failure("hello"), .notAPrivateKey)
        XCTAssertEqual(failure(""), .notAPrivateKey)
        XCTAssertEqual(failure("-----BEGIN DSA PRIVATE KEY-----\nAAAA\n-----END DSA PRIVATE KEY-----"), .unsupported("A DSA key"))
        XCTAssertEqual(failure("-----BEGIN RSA PRIVATE KEY-----\nAAAA"), .damaged)
    }

    /// A damaged file is refused; it must not bring the app down.
    func testDamagedFiles() throws {
        for (name, arguments) in kinds where name != "rsa3" {
            let lines = try generate(name, arguments: arguments).split(separator: "\n").map(String.init)
            let bytes = Array(Data(base64Encoded: lines.dropFirst().dropLast().joined())!)
            func file(_ bytes: [UInt8]) -> String {
                ([lines[0], Data(bytes).base64EncodedString(), lines.last!]).joined(separator: "\n")
            }
            for length in stride(from: 0, to: bytes.count - 1, by: 7) {
                XCTAssertNotNil(failure(file(Array(bytes.prefix(length)))), "\(name) cut to \(length)")
            }
            for index in stride(from: 0, to: bytes.count, by: 5) {
                var changed = bytes
                changed[index] = changed[index] == 0xFF ? 0 : 0xFF
                _ = failure(file(changed))
            }
        }
    }

    func testRSASignatures() throws {
        guard case .rsa(let pair) = try SSHPrivateKey(text: generate("rsa", arguments: ["-t", "rsa", "-b", "2048"]), passphrase: nil)
        else { return XCTFail("not RSA") }
        let publicKey = SecKeyCreateWithData(
            Data(DERReader.encode(0x30, [pair.modulus, pair.publicExponent]
                .flatMap { DERReader.encode(0x02, DERReader.positive($0)) })) as CFData,
            [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary, nil)!
        let data = Data("sign me".utf8)
        let signature = try pair.sign(data, with: .rsaSignatureMessagePKCS1v15SHA256)
        XCTAssertTrue(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, data as CFData, signature as CFData, nil))
    }

    func testRemainder() {
        func number(_ value: Int) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }
        for (a, b) in [(1_000_003, 7), (12, 13), (13, 13), (0, 5), (Int.max, 65537), (255, 256), (5, 1)] {
            XCTAssertEqual(RSAKeyPair.remainder(number(a), modulo: number(b)).reduce(0) { $0 << 8 | Int($1) }, a % b, "\(a) % \(b)")
        }
    }

    // MARK: Against OpenSSH

    /// The system's SSH server on a port of its own, letting in the keys made here.
    private func startServer(_ name: String) async throws -> (process: Process, port: Int) {
        guard FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd") else { throw XCTSkip("no sshd") }
        _ = try generate("host-\(name)", arguments: ["-t", "ed25519"])
        let probe = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton).bind(host: "127.0.0.1", port: 0).get()
        let port = probe.localAddress!.port!
        try await probe.close().get()
        try """
            Port \(port)
            ListenAddress 127.0.0.1
            HostKey \(path("host-\(name)"))
            PidFile none
            AuthorizedKeysFile \(path("authorized"))
            PasswordAuthentication no
            KbdInteractiveAuthentication no
            UsePAM no
            StrictModes no
            PermitTTY no
            ForceCommand /usr/bin/false
            """.write(toFile: path("conf-\(name)"), atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd")
        process.arguments = ["-D", "-f", path("conf-\(name)"), "-E", path("log-\(name)")]
        try process.run()
        for _ in 0..<50 {
            if let channel = try? await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: "127.0.0.1", port: port).get() {
                try? await channel.close().get()
                return (process, port)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        process.terminate()
        throw XCTSkip("sshd didn't start")
    }

    private func authorize(_ names: [String]) throws {
        try names.map { try String(contentsOfFile: path($0) + ".pub", encoding: .utf8) }.joined()
            .write(toFile: path("authorized"), atomically: true, encoding: .utf8)
    }

    private func tunnel(config: String = "") -> SSHTunnel {
        let blocks = SSHConfigFile.parse(config)
        return SSHTunnel(hostKeyStore: SSHHostKeyStore(fileURL: folder.appendingPathComponent("trusted.json")),
                         knownHosts: { SSHKnownHosts(text: "") }, config: { blocks })
    }

    /// OpenSSH refuses SHA-1 signatures since 8.8, which is all the library makes for RSA.
    func testSigningInToOpenSSH() async throws {
        let names = ["ed25519", "rsa", "p256", "p384", "p521", "rsa-pem"]
        for (name, arguments) in kinds where names.contains(name) { _ = try generate(name, arguments: arguments) }
        try authorize(names)
        let server = try await startServer("a")
        defer { server.process.terminate() }
        for name in names {
            let tunnel = tunnel()
            _ = try await tunnel.start(
                ssh: SSHConfig(host: "127.0.0.1", port: server.port, username: NSUserName(), authMethod: .privateKey(path: path(name))),
                secrets: Secrets(), remoteHost: "127.0.0.1", remotePort: 1)
            await tunnel.stop()
        }
    }

    func testJumpHosts() async throws {
        for name in ["first", "second", "stranger"] { _ = try generate(name, arguments: ["-t", "ed25519"]) }
        try authorize(["first", "second"])
        let (outer, inner) = (try await startServer("outer"), try await startServer("inner"))
        defer { outer.process.terminate(); inner.process.terminate() }
        // Greets whoever connects, the way MySQL does.
        let greeter = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.execute { channel.writeAndFlush(ByteBuffer(string: "hello"), promise: nil) }
                return channel.eventLoop.makeSucceededVoidFuture()
            }.bind(host: "127.0.0.1", port: 0).get()
        func host(_ alias: String, _ port: Int, key: String, jump: String? = nil) -> String {
            "Host \(alias)\n HostName 127.0.0.1\n Port \(port)\n IdentityFile \(path("gone"))\n IdentityFile \(path(key))\n"
                + (jump.map { " ProxyJump \($0)\n" } ?? "")
        }
        let config = host("bastion", outer.port, key: "first") + host("db", inner.port, key: "second", jump: "bastion")
            + host("closed", outer.port, key: "stranger") + host("behind", inner.port, key: "second", jump: "closed")
        func start(_ alias: String, _ tunnel: SSHTunnel) async throws -> NetworkEndpoint {
            try await tunnel.start(ssh: SSHConfig(host: "", username: "", authMethod: .password, configAlias: alias),
                                   secrets: Secrets(), remoteHost: "127.0.0.1", remotePort: greeter.localAddress!.port!)
        }

        let open = tunnel(config: config)
        let endpoint = try await start("db", open)
        let greeting = expectation(description: "greeting")
        let reader = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { $0.pipeline.addHandler(Greeting(greeting)) }
            .connect(host: endpoint.host, port: endpoint.port).get()
        await fulfillment(of: [greeting], timeout: 10)
        try? await reader.close().get()
        await open.stop()
        let log = try String(contentsOfFile: path("log-inner"), encoding: .utf8)
        XCTAssertTrue(log.contains("Accepted publickey"), log)

        do {
            _ = try await start("behind", tunnel(config: config))
            XCTFail("got past a jump host that doesn't know the key")
        } catch DatabaseError.connectionFailed(let message) {
            XCTAssertTrue(message.contains(":\(outer.port)"), message)
        }
        try await greeter.close().get()
    }

    private final class Greeting: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        private let expectation: XCTestExpectation
        init(_ expectation: XCTestExpectation) { self.expectation = expectation }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if String(buffer: unwrapInboundIn(data)) == "hello" { expectation.fulfill() }
        }
    }
}
