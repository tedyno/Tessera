import Foundation
import DBKit
@preconcurrency import Citadel
import NIOCore
import NIOPosix
import NIOSSH
import Crypto

/// An SSH tunnel doing local port forwarding: connects to an SSH server, opens a
/// local listener on 127.0.0.1, and forwards each accepted connection through the
/// SSH server to `remoteHost:remotePort` via a direct-tcpip channel. The database
/// driver then connects to the returned local endpoint, unaware of SSH.
public actor SSHTunnel {
    /// The server that forwards, preceded by the jump hosts it is reached through.
    private var clients: [SSHClient] = []
    private var serverChannel: Channel?
    /// Bumped by every start and stop, so that an attempt overtaken by either closes what
    /// it opened instead of leaving a listener nobody knows about.
    private var attempt = 0
    private let hostKeyStore: SSHHostKeyStore
    private let knownHosts: @Sendable () -> SSHKnownHosts
    private let configBlocks: @Sendable () -> [SSHConfigBlock]

    // Shared singleton group so the tunnel never leaks its own event-loop threads.
    private var group: MultiThreadedEventLoopGroup { .singleton }

    public init() { self.init(hostKeyStore: .standard(), knownHosts: { .loadDefault() }) }

    init(hostKeyStore: SSHHostKeyStore, knownHosts: @escaping @Sendable () -> SSHKnownHosts,
         config: @escaping @Sendable () -> [SSHConfigBlock] = { SSHConfigFile.loadDefault() }) {
        self.hostKeyStore = hostKeyStore
        self.knownHosts = knownHosts
        self.configBlocks = config
    }

    /// Establishes the tunnel and returns the local endpoint to connect to.
    public func start(
        ssh: SSHConfig,
        secrets: Secrets,
        remoteHost: String,
        remotePort: Int
    ) async throws -> NetworkEndpoint {
        await stop()
        attempt += 1
        let attempt = attempt

        // A profile may name a ~/.ssh/config alias instead of spelling everything out;
        // resolve it now so later edits to that file are picked up.
        let client: SSHClient
        do {
            client = try await connect(along: Self.route(ssh, in: configBlocks()), secrets: secrets, attempt: attempt)
        } catch {
            if attempt == self.attempt { await stop() }   // the jump hosts it did get into
            throw error
        }

        let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 32)
            .childChannelOption(ChannelOptions.autoRead, value: false)   // see ForwardHandler
            .childChannelInitializer { localChannel in
                // NIO only starts reading the child channel once this initializer
                // future completes, so the glue is guaranteed to be in place first.
                localChannel.eventLoop.makeFutureWithTask {
                    let remoteChannel = try await client.createDirectTCPIPChannel(
                        using: SSHChannelType.DirectTCPIP(
                            targetHost: remoteHost,
                            targetPort: remotePort,
                            originatorAddress: originator)
                    ) { sshChannel in
                        // The forwarder must be in place *before* the channel goes
                        // active: a server that speaks first (MySQL sends its greeting
                        // immediately) would otherwise have those bytes arrive at an
                        // empty pipeline and be dropped. Citadel already installs
                        // DataToBufferCodec, so this channel speaks plain ByteBuffer.
                        sshChannel.setOption(ChannelOptions.autoRead, value: false).flatMap {
                            sshChannel.pipeline.addHandler(ForwardHandler(peer: localChannel))
                        }
                    }
                    // Only the local side is left to wire; the remote side is done above.
                    try await localChannel.pipeline.addHandler(ForwardHandler(peer: remoteChannel)).get()
                }
            }

        do {
            let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
            guard attempt == self.attempt, !Task.isCancelled else {
                try? await channel.close().get()
                try? await client.close()
                throw CancellationError()
            }
            self.serverChannel = channel
            guard let port = channel.localAddress?.port else {
                throw DatabaseError.connectionFailed("SSH tunnel: no local port bound")
            }
            return NetworkEndpoint(host: "127.0.0.1", port: port)
        } catch let error as CancellationError {
            throw error
        } catch {
            await stop()
            throw DatabaseError.connectionFailed("SSH tunnel bind failed: \(error)")
        }
    }

    public func stop() async {
        attempt += 1
        let (serverChannel, clients) = (serverChannel, clients)
        self.serverChannel = nil
        self.clients = []
        if let serverChannel { try? await serverChannel.close().get() }
        for client in clients.reversed() { try? await client.close() }
    }

    private func connect(along route: Route, secrets: Secrets, attempt: Int) async throws -> SSHClient {
        var previous: SSHClient?
        for hop in route.jumps {
            previous = try await connect(to: hop, method: Self.authentication(ofJumpHost: hop, for: route.target),
                                         secrets: Secrets(sshPassphrase: secrets.sshPassphrase),
                                         through: previous, attempt: attempt)
        }
        do {
            return try await connect(to: route.target, method: route.target.authMethod, secrets: secrets,
                                     through: previous, attempt: attempt)
        } catch DatabaseError.connectionFailed(let message) where route.needsProgram {
            throw DatabaseError.connectionFailed(message + "\n~/.ssh/config reaches this host with a ProxyCommand, "
                + "which Tessera can't run. ProxyJump works.")
        }
    }

    /// Logs in to one server, directly or through the one before it, and checks its key.
    ///
    /// TOFU host-key checking: a key from ~/.ssh/known_hosts or the app's own store
    /// passes; a first-time host is recorded after the connect succeeds; a contradicting
    /// key aborts with SSHHostKeyMismatchError so the UI can offer a deliberate "trust the
    /// new key".
    private func connect(to server: SSHConfig, method: SSHAuthMethod, secrets: Secrets,
                         through previous: SSHClient?, attempt: Int) async throws -> SSHClient {
        let username = server.username
        let authentication: @Sendable () -> SSHAuthenticationMethod
        switch method {
        case .password:
            let password = secrets.sshPassword ?? ""
            authentication = { .passwordBased(username: username, password: password) }
        case .privateKey(let path):
            let key = try Self.loadKey(at: path, passphrase: secrets.sshPassphrase)
            authentication = { .custom(SSHKeyOffers(username: username, key: key)) }
        }
        let validator = TOFUHostKeyValidator(
            host: server.host, port: server.port,
            knownHosts: knownHosts(),
            stored: hostKeyStore.storedKey(host: server.host, port: server.port))

        let client: SSHClient
        do {
            if let previous {
                client = try await previous.jump(to: SSHClientSettings(
                    host: server.host, port: server.port,
                    authenticationMethod: authentication, hostKeyValidator: .custom(validator)))
            } else {
                client = try await SSHClient.connect(
                    host: server.host, port: server.port,
                    authenticationMethod: authentication(), hostKeyValidator: .custom(validator),
                    reconnect: .never, channelHandlers: [KeepAliveHandler()])
            }
        } catch {
            // The library may wrap the promise failure; the validator's own
            // record of the mismatch is authoritative either way.
            if let refusal = validator.currentRefusal { throw refusal }
            throw DatabaseError.connectionFailed(Self.message(for: error, server: server, method: method))
        }
        if let firstUse = validator.currentFirstUse {
            hostKeyStore.record(host: server.host, port: server.port,
                                algorithm: firstUse.algorithm, keyBase64: firstUse.keyBase64)
        }
        guard attempt == self.attempt, !Task.isCancelled else {
            try? await client.close()
            throw CancellationError()
        }
        clients.append(client)
        return client
    }

    private static func message(for error: Error, server: SSHConfig, method: SSHAuthMethod) -> String {
        let place = "\(server.username)@\(server.host):\(server.port)"
        let offered = if case .password = method { "password" } else { "key" }
        switch error as? SSHClientError {
        case .allAuthenticationOptionsFailed:
            return "The SSH server didn't accept the \(offered) for \(place)."
        case .unsupportedPasswordAuthentication:
            return "The SSH server doesn't allow signing in with a password (\(place)). Use a private key."
        case .unsupportedPrivateKeyAuthentication:
            return "The SSH server doesn't allow signing in with a key (\(place))."
        default:
            return "SSH connection to \(place) failed: \(error)"
        }
    }

    // MARK: ~/.ssh/config

    struct Route {
        var target: SSHConfig
        var jumps: [SSHConfig] = []
        /// The file wants a program started to get there.
        var needsProgram = false
    }

    /// Fills a config-alias tunnel from `~/.ssh/config`, along with the jump hosts on the
    /// way. Anything the file doesn't specify falls back to the profile's own fields, then
    /// to ssh's own defaults (the login user, port 22), so a bare `Host` entry is enough.
    static func route(_ ssh: SSHConfig, in blocks: @autoclosure () -> [SSHConfigBlock]) -> Route {
        guard let alias = ssh.configAlias, !alias.isEmpty else { return Route(target: ssh) }
        let blocks = blocks()
        let resolved = SSHConfigFile.resolve(alias, in: blocks)
        var target = ssh
        target.host = resolved.hostName
        target.port = resolved.port ?? (ssh.port > 0 ? ssh.port : 22)
        target.username = resolved.user ?? (ssh.username.isEmpty ? NSUserName() : ssh.username)
        if let path = firstExisting(resolved.identityFiles) ?? resolved.identityFile {
            target.authMethod = .privateKey(path: path)
        }
        let jumps = SSHConfigFile.jumps(to: resolved, in: blocks).map { hop in
            SSHConfig(host: hop.hostName, port: hop.port ?? 22, username: hop.user ?? NSUserName(),
                      authMethod: (firstExisting(hop.identityFiles) ?? hop.identityFile)
                          .map { .privateKey(path: $0) } ?? .password)
        }
        let needsProgram = if case .command = resolved.proxy { true } else { false }
        return Route(target: target, jumps: jumps, needsProgram: needsProgram)
    }

    /// A jump host is signed in to with a key only: the profile's password belongs to the
    /// server behind it. Without a key of its own it gets one of ssh's usual ones, or the
    /// target's.
    private static func authentication(ofJumpHost hop: SSHConfig, for target: SSHConfig) throws -> SSHAuthMethod {
        if case .privateKey = hop.authMethod { return hop.authMethod }
        if let path = firstExisting(["~/.ssh/id_rsa", "~/.ssh/id_ecdsa", "~/.ssh/id_ed25519"]) {
            return .privateKey(path: path)
        }
        if case .privateKey = target.authMethod { return target.authMethod }
        throw DatabaseError.connectionFailed(
            "The jump host \(hop.host) needs a private key. Add an IdentityFile for it to ~/.ssh/config.")
    }

    private static func firstExisting(_ paths: [String]) -> String? {
        paths.first { FileManager.default.fileExists(atPath: ($0 as NSString).expandingTildeInPath) }
    }

    /// Loads a private key from disk, an encrypted one via the stored passphrase.
    private static func loadKey(at path: String, passphrase: String?) throws -> SSHPrivateKey {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        let key: String
        do {
            key = try String(contentsOf: url, encoding: .utf8)
        } catch {
            // Keep the underlying reason: "no such file" and "permission denied"
            // need different fixes, and a swallowed error made them identical.
            throw DatabaseError.connectionFailed(
                "Cannot read the SSH private key at \(path): \(error.localizedDescription)")
        }
        do {
            return try SSHPrivateKey(text: key, passphrase: passphrase)
        } catch {
            throw DatabaseError.connectionFailed("Can't use the SSH key at \(path): \(error.message)")
        }
    }
}

/// Trust-on-first-use host-key validation for the tunnel. Runs on the SSH
/// handshake's event loop; the tunnel actor reads the outcome afterwards, so
/// the two fields live behind a lock.
final class TOFUHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let knownHosts: SSHKnownHosts
    private let stored: SSHHostKeyRecord?

    private let lock = NSLock()
    private var firstUse: (algorithm: String, keyBase64: String)?
    private var refusal: (any Error)?

    /// Set when the host was unknown and its key should be recorded on success.
    var currentFirstUse: (algorithm: String, keyBase64: String)? { lock.withLock { firstUse } }
    /// Why the presented key was turned away: an `SSHHostKeyMismatchError` when it
    /// contradicted the trusted one, which the user may overrule.
    var currentRefusal: (any Error)? { lock.withLock { refusal } }

    init(host: String, port: Int, knownHosts: SSHKnownHosts, stored: SSHHostKeyRecord?) {
        self.host = host
        self.port = port
        self.knownHosts = knownHosts
        self.stored = stored
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        var buffer = ByteBufferAllocator().buffer(capacity: 1024)
        hostKey.write(to: &buffer)
        let blob = Data(buffer.readableBytesView)
        let keyBase64 = blob.base64EncodedString()
        let algorithm = SSHHostKeys.algorithm(ofBlob: blob) ?? "unknown"

        func refuse(_ error: any Error) {
            lock.withLock { refusal = error }
            validationCompletePromise.fail(error)
        }
        func fail(expected: String) {
            refuse(SSHHostKeyMismatchError(
                host: host, port: port,
                expectedFingerprint: expected,
                presentedFingerprint: SSHHostKeys.fingerprint(ofBlob: blob),
                presentedAlgorithm: algorithm,
                presentedKeyBase64: keyBase64))
        }

        // The user's own known_hosts outranks the app store in both directions:
        // a key it vouches for passes, one it contradicts fails — unless the user was
        // shown exactly this key and chose to trust it.
        switch knownHosts.evaluate(host: host, port: port,
                                   algorithm: algorithm, keyBase64: keyBase64) {
        case .trusted:
            validationCompletePromise.succeed(())
        case .revoked:
            refuse(DatabaseError.connectionFailed(
                "The SSH server \(host) identifies with a key that ~/.ssh/known_hosts marks as revoked."))
        case .mismatch(let expectedFingerprint):
            if let stored, stored.isConfirmed == true, stored.keyBase64 == keyBase64 {
                validationCompletePromise.succeed(())
            } else {
                fail(expected: expectedFingerprint)
            }
        case .unknown:
            if let stored {
                if stored.keyBase64 == keyBase64 {
                    validationCompletePromise.succeed(())
                } else {
                    fail(expected: stored.fingerprint)
                }
            } else {
                // First use: accept and let the tunnel record it after the
                // connect actually succeeds.
                lock.withLock { firstUse = (algorithm, keyBase64) }
                validationCompletePromise.succeed(())
            }
        }
    }
}
