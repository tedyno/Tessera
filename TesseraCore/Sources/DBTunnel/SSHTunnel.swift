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
    private var client: SSHClient?
    private var serverChannel: Channel?
    /// Bumped by every start and stop, so that an attempt overtaken by either closes what
    /// it opened instead of leaving a listener nobody knows about.
    private var attempt = 0
    private let hostKeyStore: SSHHostKeyStore
    private let knownHosts: @Sendable () -> SSHKnownHosts

    // Shared singleton group so the tunnel never leaks its own event-loop threads.
    private var group: MultiThreadedEventLoopGroup { .singleton }

    public init() { self.init(hostKeyStore: .standard(), knownHosts: { .loadDefault() }) }

    init(hostKeyStore: SSHHostKeyStore, knownHosts: @escaping @Sendable () -> SSHKnownHosts) {
        self.hostKeyStore = hostKeyStore
        self.knownHosts = knownHosts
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
        let ssh = Self.applyingConfigAlias(ssh)

        let auth: SSHAuthenticationMethod
        switch ssh.authMethod {
        case .password:
            auth = .passwordBased(username: ssh.username, password: secrets.sshPassword ?? "")
        case .privateKey(let path):
            auth = try Self.privateKeyAuth(username: ssh.username, path: path,
                                           passphrase: secrets.sshPassphrase)
        }

        // TOFU host-key checking: a key from ~/.ssh/known_hosts or the app's own
        // store passes; a first-time host is recorded after the connect succeeds;
        // a contradicting key aborts with SSHHostKeyMismatchError so the UI can
        // offer a deliberate "trust the new key".
        let validator = TOFUHostKeyValidator(
            host: ssh.host, port: ssh.port,
            knownHosts: knownHosts(),
            stored: hostKeyStore.storedKey(host: ssh.host, port: ssh.port))

        let client: SSHClient
        do {
            client = try await SSHClient.connect(
                host: ssh.host,
                port: ssh.port,
                authenticationMethod: auth,
                hostKeyValidator: .custom(validator),
                reconnect: .never,
                channelHandlers: [KeepAliveHandler()])
        } catch {
            // The library may wrap the promise failure; the validator's own
            // record of the mismatch is authoritative either way.
            if let refusal = validator.currentRefusal { throw refusal }
            throw DatabaseError.connectionFailed("SSH connect failed: \(error)")
        }
        if let firstUse = validator.currentFirstUse {
            hostKeyStore.record(host: ssh.host, port: ssh.port,
                                algorithm: firstUse.algorithm, keyBase64: firstUse.keyBase64)
        }
        guard attempt == self.attempt, !Task.isCancelled else {
            try? await client.close()
            throw CancellationError()
        }
        self.client = client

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
        let (serverChannel, client) = (serverChannel, client)
        self.serverChannel = nil
        self.client = nil
        if let serverChannel { try? await serverChannel.close().get() }
        if let client { try? await client.close() }
    }

    /// Fills a config-alias tunnel from `~/.ssh/config`. Anything the file doesn't
    /// specify falls back to the profile's own fields, then to ssh's own defaults
    /// (the login user, port 22), so a bare `Host` entry is enough.
    static func applyingConfigAlias(_ ssh: SSHConfig) -> SSHConfig {
        guard let alias = ssh.configAlias, !alias.isEmpty else { return ssh }
        let resolved = SSHConfigFile.resolve(alias, in: SSHConfigFile.loadDefault())
        var result = ssh
        result.host = resolved.hostName
        result.port = resolved.port ?? (ssh.port > 0 ? ssh.port : 22)
        result.username = resolved.user ?? (ssh.username.isEmpty ? NSUserName() : ssh.username)
        if let identityFile = resolved.identityFile {
            result.authMethod = .privateKey(path: identityFile)
        }
        return result
    }

    /// Loads an OpenSSH private key from disk and builds the matching auth method.
    /// Supports ed25519 and RSA keys, encrypted ones via the stored passphrase.
    private static func privateKeyAuth(username: String, path: String,
                                       passphrase: String?) throws -> SSHAuthenticationMethod {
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
        let decryptionKey = passphrase.flatMap { $0.isEmpty ? nil : Data($0.utf8) }

        var failures: [String] = []
        do {
            return .ed25519(username: username,
                            privateKey: try Curve25519.Signing.PrivateKey(
                                sshEd25519: key, decryptionKey: decryptionKey))
        } catch {
            failures.append("ed25519: \(error)")
        }
        do {
            return .rsa(username: username,
                        privateKey: try Insecure.RSA.PrivateKey(
                            sshRsa: key, decryptionKey: decryptionKey))
        } catch {
            failures.append("RSA: \(error)")
        }
        throw DatabaseError.connectionFailed(
            "Could not load the SSH key at \(path)"
            + (decryptionKey == nil ? " (add the passphrase if the key is encrypted)" : "")
            + " — " + failures.joined(separator: "; "))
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
