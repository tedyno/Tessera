@preconcurrency import Citadel
import Foundation
import NIOCore
import NIOSSH

/// RSA as servers want it today. The SSH library signs with SHA-1 only, which OpenSSH has
/// turned away since 8.8 (2021).
private protocol RSASignatureScheme: Sendable {
    static var name: String { get }
    static var algorithm: SecKeyAlgorithm { get }
}

private enum RSASHA256: RSASignatureScheme {
    static let name = "rsa-sha2-256"
    static let algorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA256
}

/// For servers from before 2016, which know nothing better.
private enum RSASHA1: RSASignatureScheme {
    static let name = "ssh-rsa"
    static let algorithm = SecKeyAlgorithm.rsaSignatureMessagePKCS1v15SHA1
}

private struct RSASSHKey<Scheme: RSASignatureScheme>: NIOSSHPrivateKeyProtocol {
    static var keyPrefix: String { Scheme.name }
    let pair: RSAKeyPair

    var publicKey: any NIOSSHPublicKeyProtocol { Public(pair: pair) }

    func signature<D: DataProtocol>(for data: D) throws -> any NIOSSHSignatureProtocol {
        Signature(rawRepresentation: try pair.sign(Data(data), with: Scheme.algorithm))
    }

    struct Public: NIOSSHPublicKeyProtocol {
        static var publicKeyPrefix: String { Scheme.name }
        let pair: RSAKeyPair

        var rawRepresentation: Data {
            var buffer = ByteBuffer()
            for number in [pair.publicExponent, pair.modulus] { buffer.writeSSHField(DERReader.positive(number)) }
            return Data(buffer.readableBytesView)
        }

        /// The library puts the signature scheme in front of the key as well, but a key is
        /// always called `ssh-rsa`, whichever way it signs (RFC 8332), so the name is
        /// written over.
        func write(to buffer: inout ByteBuffer) -> Int {
            var name = ByteBuffer()
            name.writeSSHField(Array(Scheme.name.utf8))
            let start = buffer.writerIndex - name.readableBytes
            guard start >= buffer.readerIndex, buffer.getSlice(at: start, length: name.readableBytes) == name else {
                return buffer.writeBytes(rawRepresentation)
            }
            buffer.moveWriterIndex(to: start)
            return buffer.writeSSHField(Array("ssh-rsa".utf8)) + buffer.writeBytes(rawRepresentation) - name.readableBytes
        }

        // Only a server checks signatures or reads keys.
        func isValidSignature<D: DataProtocol>(_: any NIOSSHSignatureProtocol, for _: D) -> Bool { false }
        static func read(from _: inout ByteBuffer) throws -> Self { throw SSHKeyFileError.unsupported(Scheme.name) }
    }

    struct Signature: NIOSSHSignatureProtocol {
        static var signaturePrefix: String { Scheme.name }
        let rawRepresentation: Data
        func write(to buffer: inout ByteBuffer) -> Int { buffer.writeSSHField(Array(rawRepresentation)) }
        static func read(from _: inout ByteBuffer) throws -> Self { throw SSHKeyFileError.unsupported(Scheme.name) }
    }
}

private extension ByteBuffer {
    @discardableResult
    mutating func writeSSHField(_ bytes: [UInt8]) -> Int { writeInteger(UInt32(bytes.count)) + writeBytes(bytes) }
}

extension SSHPrivateKey {
    /// What to offer the server, most modern first.
    var offers: [NIOSSHPrivateKey] {
        switch self {
        case .ed25519(let key): [NIOSSHPrivateKey(ed25519Key: key)]
        case .p256(let key): [NIOSSHPrivateKey(p256Key: key)]
        case .p384(let key): [NIOSSHPrivateKey(p384Key: key)]
        case .p521(let key): [NIOSSHPrivateKey(p521Key: key)]
        case .rsa(let pair): [NIOSSHPrivateKey(custom: RSASSHKey<RSASHA256>(pair: pair)),
                              NIOSSHPrivateKey(custom: RSASSHKey<RSASHA1>(pair: pair))]
        }
    }
}

/// Offers one key in every way it can sign. Used on the connection's event loop only.
final class SSHKeyOffers: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private var keys: [NIOSSHPrivateKey]

    init(username: String, key: SSHPrivateKey) {
        self.username = username
        keys = key.offers
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard availableMethods.contains(.publicKey) else {
            return nextChallengePromise.fail(SSHClientError.unsupportedPrivateKeyAuthentication)
        }
        guard !keys.isEmpty else {
            return nextChallengePromise.fail(SSHClientError.allAuthenticationOptionsFailed)
        }
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: username, serviceName: "", offer: .privateKey(.init(privateKey: keys.removeFirst()))))
    }
}
