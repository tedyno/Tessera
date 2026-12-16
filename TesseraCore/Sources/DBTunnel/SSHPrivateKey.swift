import CommonCrypto
import Crypto
import Foundation

/// Why a private key file can't be used, in words that say what to do about it.
enum SSHKeyFileError: Error, Equatable {
    case notAPrivateKey, publicKey, putty
    case needsPassphrase, wrongPassphrase
    case unsupported(String)
    case damaged

    var message: String {
        switch self {
        case .notAPrivateKey: "it isn't a private key."
        case .publicKey: "it is the public half. Pick the file without “.pub”."
        case .putty: "it is in PuTTY's format. Export it as an OpenSSH key from PuTTYgen first."
        case .needsPassphrase: "it is encrypted. Enter its passphrase."
        case .wrongPassphrase: "the passphrase doesn't open it."
        case .unsupported(let what): "\(what) isn't supported. An ed25519, ECDSA or RSA key in OpenSSH format works."
        case .damaged: "its contents are damaged."
        }
    }
}

/// A private key read from a file: OpenSSH's own format, or the PEM ones that cloud
/// consoles and older tools hand out.
enum SSHPrivateKey: Sendable {
    case ed25519(Curve25519.Signing.PrivateKey)
    case p256(P256.Signing.PrivateKey)
    case p384(P384.Signing.PrivateKey)
    case p521(P521.Signing.PrivateKey)
    case rsa(RSAKeyPair)

    init(text: String, passphrase: String?) throws(SSHKeyFileError) {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.hasPrefix("PuTTY-User-Key-File") }) { throw .putty }
        guard let start = lines.firstIndex(where: { $0.hasPrefix("-----BEGIN ") && $0.hasSuffix("PRIVATE KEY-----") }) else {
            let isPublic = lines.contains { $0.hasPrefix("ssh-") || $0.hasPrefix("ecdsa-") || $0.contains("PUBLIC KEY-----") }
            throw isPublic ? .publicKey : .notAPrivateKey
        }
        let label = lines[start].dropFirst("-----BEGIN ".count).dropLast("-----".count)
        guard let end = lines[start...].firstIndex(of: "-----END \(label)-----") else { throw .damaged }
        let body = lines[start + 1..<end]
        let headers = body.filter { $0.contains(":") }
        guard let decoded = Data(base64Encoded: body.filter { !$0.contains(":") }.joined()) else { throw .damaged }
        var bytes = Array(decoded)
        let secret = passphrase.flatMap { $0.isEmpty ? nil : Array($0.utf8) }

        let isEncrypted = headers.contains { $0.hasPrefix("Proc-Type:") && $0.contains("ENCRYPTED") }
        if isEncrypted { bytes = try Self.decryptPEM(bytes, headers: headers, passphrase: secret) }
        do throws(SSHKeyFileError) {
            switch label {
            case "OPENSSH PRIVATE KEY": self = try Self.openSSH(bytes, passphrase: secret)
            case "RSA PRIVATE KEY": self = .rsa(try RSAKeyPair(pkcs1: bytes))
            case "EC PRIVATE KEY": self = try Self.ellipticCurve(sec1: bytes)
            case "PRIVATE KEY": self = try Self.pkcs8(bytes)
            case "ENCRYPTED PRIVATE KEY": throw .unsupported("An encrypted PKCS #8 key")
            default: throw .unsupported("A \(label.split(separator: " ").first ?? "") key")
            }
        } catch {
            // This format has no other way to tell that the passphrase was wrong.
            throw isEncrypted && error == .damaged ? .wrongPassphrase : error
        }
    }

    // MARK: PEM

    /// `SEQUENCE { 1, OCTET STRING scalar, [0] curve, [1] BIT STRING point }`. The curve
    /// may be spelled out number by number (macOS's own ssh-keygen does that), so it is
    /// told by the size and confirmed by the point.
    private static func ellipticCurve(sec1 bytes: [UInt8]) throws(SSHKeyFileError) -> SSHPrivateKey {
        var outer = DERReader(bytes)
        guard var fields = outer.read(0x30).map(DERReader.init), fields.read(0x02) != nil,
              let scalar = fields.read(0x04) else { throw .damaged }
        _ = fields.read(0xA0)
        var wrapped = fields.read(0xA1).map(DERReader.init)
        let point = wrapped?.read(0x03).map { Data($0.dropFirst()) }
        let key = try ellipticCurve(scalar: scalar, size: scalar.count)
        guard point == nil || point == key.point else { throw .unsupported("Its elliptic curve") }
        return key
    }

    /// `size` is the curve's, in bytes; the scalar may come shorter or with a zero in front.
    private static func ellipticCurve(scalar: [UInt8], size: Int) throws(SSHKeyFileError) -> SSHPrivateKey {
        let digits = scalar.drop { $0 == 0 }
        let padded = Array(repeating: 0, count: max(0, size - digits.count)) + digits
        let key: SSHPrivateKey? = switch size {
        case 32: (try? P256.Signing.PrivateKey(rawRepresentation: padded)).map { .p256($0) }
        case 48: (try? P384.Signing.PrivateKey(rawRepresentation: padded)).map { .p384($0) }
        case 66: (try? P521.Signing.PrivateKey(rawRepresentation: padded)).map { .p521($0) }
        default: nil
        }
        guard let key else { throw .damaged }
        return key
    }

    /// The public half of an elliptic-curve key, uncompressed.
    private var point: Data? {
        switch self {
        case .p256(let key): key.publicKey.x963Representation
        case .p384(let key): key.publicKey.x963Representation
        case .p521(let key): key.publicKey.x963Representation
        case .ed25519, .rsa: nil
        }
    }

    /// `SEQUENCE { version, SEQUENCE { algorithm, … }, OCTET STRING key }`
    private static func pkcs8(_ bytes: [UInt8]) throws(SSHKeyFileError) -> SSHPrivateKey {
        var outer = DERReader(bytes)
        guard var fields = outer.read(0x30).map(DERReader.init), fields.read(0x02) != nil,
              var algorithm = fields.read(0x30).map(DERReader.init), let identifier = algorithm.read(0x06),
              let key = fields.read(0x04) else { throw .damaged }
        switch identifier {
        case [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]:   // rsaEncryption
            return .rsa(try RSAKeyPair(pkcs1: key))
        case [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]:               // ecPublicKey
            return try ellipticCurve(sec1: key)
        case [0x2B, 0x65, 0x70]:                                       // Ed25519
            var inner = DERReader(key)
            guard let seed = inner.read(0x04),
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { throw .damaged }
            return .ed25519(key)
        default: throw .unsupported("This kind of PKCS #8 key")
        }
    }

    /// OpenSSL's traditional encryption: `DEK-Info: AES-128-CBC,<iv>` and a key made by
    /// chaining MD5 over the passphrase and the first eight bytes of the IV.
    private static func decryptPEM(_ bytes: [UInt8], headers: [String],
                                   passphrase: [UInt8]?) throws(SSHKeyFileError) -> [UInt8] {
        let info = headers.first { $0.hasPrefix("DEK-Info:") }?.dropFirst("DEK-Info:".count)
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        guard info.count == 2, let iv = bytesFromHex(info[1]), iv.count == 16 else {
            throw .unsupported("Its encryption")
        }
        let lengths = ["AES-128-CBC": 16, "AES-192-CBC": 24, "AES-256-CBC": 32]
        guard let length = lengths[info[0]] else { throw .unsupported("The cipher \(info[0])") }
        guard let passphrase else { throw .needsPassphrase }
        var key: [UInt8] = [], digest: [UInt8] = []
        while key.count < length {
            digest = Array(Insecure.MD5.hash(data: digest + passphrase + iv.prefix(8)))
            key += digest
        }
        guard let plain = crypt(bytes, key: Array(key.prefix(length)), iv: iv, mode: kCCModeCBC),
              let padding = plain.last, (1...16).contains(padding), plain.count >= Int(padding),
              plain.suffix(Int(padding)).allSatisfy({ $0 == padding }) else { throw .wrongPassphrase }
        return Array(plain.dropLast(Int(padding)))
    }

    private static func bytesFromHex(_ text: String) -> [UInt8]? {
        let digits = text.compactMap(\.hexDigitValue)
        guard digits.count == text.count, digits.count % 2 == 0 else { return nil }
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) }
    }

    fileprivate static func crypt(_ bytes: [UInt8], key: [UInt8], iv: [UInt8], mode: Int) -> [UInt8]? {
        guard bytes.count % 16 == 0 else { return nil }
        var cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(kCCDecrypt), CCMode(mode), CCAlgorithm(kCCAlgorithmAES),
                                      CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0,
                                      mode == kCCModeCTR ? CCModeOptions(kCCModeOptionCTR_BE) : 0, &cryptor)
                == kCCSuccess else { return nil }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: bytes.count)
        var moved = 0
        guard CCCryptorUpdate(cryptor, bytes, bytes.count, &output, output.count, &moved) == kCCSuccess,
              moved == bytes.count else { return nil }
        return output
    }

    // MARK: OpenSSH

    private static func openSSH(_ bytes: [UInt8], passphrase: [UInt8]?) throws(SSHKeyFileError) -> SSHPrivateKey {
        let magic = Array("openssh-key-v1\0".utf8)
        guard bytes.starts(with: magic) else { throw .damaged }
        var file = SSHReader(Array(bytes.dropFirst(magic.count)))
        guard let cipher = file.text(), let derivation = file.text(), let options = file.string(),
              let count = file.integer(), count == 1, file.string() != nil, var secret = file.string()
        else { throw .damaged }

        if cipher != "none" {
            let modes = ["aes128-ctr": (16, kCCModeCTR), "aes192-ctr": (24, kCCModeCTR), "aes256-ctr": (32, kCCModeCTR),
                         "aes128-cbc": (16, kCCModeCBC), "aes192-cbc": (24, kCCModeCBC), "aes256-cbc": (32, kCCModeCBC)]
            guard derivation == "bcrypt", let (length, mode) = modes[cipher] else { throw .unsupported("The cipher \(cipher)") }
            guard let passphrase else { throw .needsPassphrase }
            var parameters = SSHReader(options)
            // Every round takes a moment; a file asking for thousands would never open.
            guard let salt = parameters.string(), let rounds = parameters.integer(), (1...1024).contains(rounds)
            else { throw .damaged }
            let derived = BcryptKDF.derive(passphrase: passphrase, salt: salt, rounds: rounds, length: length + 16)
            guard let plain = crypt(secret, key: Array(derived.prefix(length)), iv: Array(derived.suffix(16)), mode: mode)
            else { throw .damaged }
            secret = plain
        }

        var key = SSHReader(secret)
        guard let check = key.integer(), check == key.integer() else {
            throw cipher == "none" ? .damaged : .wrongPassphrase
        }
        guard let type = key.text() else { throw .damaged }
        switch type {
        case "ssh-ed25519":
            guard key.string() != nil, let pair = key.string(), pair.count == 64,
                  let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: pair.prefix(32)) else { throw .damaged }
            return .ed25519(key)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            guard key.string() != nil, key.string() != nil, let scalar = key.string() else { throw .damaged }
            return try ellipticCurve(scalar: scalar, size: type.hasSuffix("256") ? 32 : type.hasSuffix("384") ? 48 : 66)
        case "ssh-rsa":
            guard let modulus = key.string(), let exponent = key.string(), let secret = key.string(),
                  let inverse = key.string(), let p = key.string(), let q = key.string() else { throw .damaged }
            return .rsa(try RSAKeyPair(modulus: modulus, publicExponent: exponent, privateExponent: secret,
                                       p: p, q: q, inverse: inverse))
        case let type where type.hasPrefix("sk-"):
            throw .unsupported("A key on a security token")
        default:
            throw .unsupported("A key of type \(type)")
        }
    }
}

/// An RSA key with the signatures SSH servers ask for.
struct RSAKeyPair: @unchecked Sendable {
    let modulus: [UInt8]
    let publicExponent: [UInt8]
    private let key: SecKey

    /// The nine numbers of a PKCS #1 file.
    init(pkcs1 bytes: [UInt8]) throws(SSHKeyFileError) {
        var outer = DERReader(bytes)
        guard var fields = outer.read(0x30).map(DERReader.init), fields.read(0x02) != nil,
              let modulus = fields.read(0x02), let exponent = fields.read(0x02) else { throw .damaged }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(Data(bytes) as CFData, attributes as CFDictionary, nil) else { throw .damaged }
        self.modulus = Array(modulus.drop { $0 == 0 })
        self.publicExponent = Array(exponent.drop { $0 == 0 })
        self.key = key
    }

    /// OpenSSH leaves out the two exponents PKCS #1 wants on top.
    init(modulus: [UInt8], publicExponent: [UInt8], privateExponent: [UInt8],
         p: [UInt8], q: [UInt8], inverse: [UInt8]) throws(SSHKeyFileError) {
        guard p.contains(where: { $0 > 1 }), q.contains(where: { $0 > 1 }) else { throw .damaged }
        let numbers = [[0], modulus, publicExponent, privateExponent, p, q,
                       Self.remainder(privateExponent, modulo: Self.decremented(p)),
                       Self.remainder(privateExponent, modulo: Self.decremented(q)), inverse]
        try self.init(pkcs1: DERReader.encode(0x30, numbers.flatMap { DERReader.encode(0x02, DERReader.positive($0)) }))
    }

    func sign(_ data: Data, with algorithm: SecKeyAlgorithm) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, algorithm, data as CFData, &error) else {
            throw error!.takeRetainedValue()
        }
        return signature as Data
    }

    private static func decremented(_ number: [UInt8]) -> [UInt8] {
        var result = number
        for index in result.indices.reversed() {
            result[index] &-= 1
            if result[index] != 0xFF { break }
        }
        return result
    }

    static func remainder(_ number: [UInt8], modulo: [UInt8]) -> [UInt8] {
        let divisor = [0] + modulo.drop { $0 == 0 }
        var rest = [UInt8](repeating: 0, count: divisor.count)
        for byte in number {
            for bit in (0..<8).reversed() {
                var carry = byte >> bit & 1
                for index in rest.indices.reversed() {
                    let next = rest[index] >> 7
                    rest[index] = rest[index] << 1 | carry
                    carry = next
                }
                guard !rest.lexicographicallyPrecedes(divisor) else { continue }
                var borrow = 0
                for index in rest.indices.reversed() {
                    let value = Int(rest[index]) - Int(divisor[index]) - borrow
                    rest[index] = UInt8(truncatingIfNeeded: value)
                    borrow = value < 0 ? 1 : 0
                }
            }
        }
        return rest
    }
}

/// The wire format of SSH: big-endian integers and strings that start with their length.
struct SSHReader {
    private var rest: ArraySlice<UInt8>
    init(_ bytes: [UInt8]) { rest = bytes[...] }

    mutating func integer() -> Int? {
        guard rest.count >= 4 else { return nil }
        defer { rest = rest.dropFirst(4) }
        return rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
    }

    mutating func string() -> [UInt8]? {
        guard let length = integer(), length <= rest.count else { return nil }
        defer { rest = rest.dropFirst(length) }
        return Array(rest.prefix(length))
    }

    mutating func text() -> String? { string().flatMap { String(bytes: $0, encoding: .utf8) } }
}

/// Just enough DER to take a key file apart and to put one together.
struct DERReader {
    private var rest: ArraySlice<UInt8>
    init(_ bytes: [UInt8]) { rest = bytes[...] }

    /// The contents of the next element, when it has this tag.
    mutating func read(_ tag: UInt8) -> [UInt8]? {
        guard rest.first == tag, rest.count >= 2 else { return nil }
        var bytes = rest.dropFirst()
        var length = Int(bytes.removeFirst())
        if length & 0x80 != 0 {
            let width = length & 0x7F
            guard (1...4).contains(width), bytes.count >= width else { return nil }
            length = bytes.prefix(width).reduce(0) { $0 << 8 | Int($1) }
            bytes = bytes.dropFirst(width)
        }
        guard length <= bytes.count else { return nil }
        rest = bytes.dropFirst(length)
        return Array(bytes.prefix(length))
    }

    static func encode(_ tag: UInt8, _ contents: [UInt8]) -> [UInt8] {
        var length = [UInt8(truncatingIfNeeded: contents.count)]
        if contents.count > 0x7F {
            length = withUnsafeBytes(of: UInt32(contents.count).bigEndian) { Array($0.drop { $0 == 0 }) }
            length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return [tag] + length + contents
    }

    /// The shortest spelling of a number that can't be mistaken for a negative one.
    static func positive(_ number: [UInt8]) -> [UInt8] {
        let digits = Array(number.drop { $0 == 0 })
        guard let first = digits.first else { return [0] }
        return first & 0x80 == 0 ? digits : [0] + digits
    }
}
