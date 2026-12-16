import Crypto
import Foundation

/// The key derivation OpenSSH protects its private keys with (`bcrypt_pbkdf`). The system
/// frameworks don't have it, and the SSH library keeps its own to itself.
enum BcryptKDF {
    static func derive(passphrase: [UInt8], salt: [UInt8], rounds: Int, length: Int) -> [UInt8] {
        let stride = (length + 31) / 32
        let chunk = (length + stride - 1) / stride
        let password = Array(SHA512.hash(data: passphrase))
        var key = [UInt8](repeating: 0, count: length)
        for block in 0..<stride {
            let counter = UInt32(block + 1)
            let suffix = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: counter >> $0) }
            var piece = hash(password: password, salt: Array(SHA512.hash(data: salt + suffix)))
            var output = piece
            for _ in 1..<max(1, rounds) {
                piece = hash(password: password, salt: Array(SHA512.hash(data: piece)))
                for index in output.indices { output[index] ^= piece[index] }
            }
            // The blocks are interleaved rather than put one after another.
            for index in 0..<chunk where index * stride + block < length {
                key[index * stride + block] = output[index]
            }
        }
        return key
    }

    private static func hash(password: [UInt8], salt: [UInt8]) -> [UInt8] {
        var cipher = Blowfish()
        let (password, salt) = (words(password), words(salt))
        cipher.expand(key: password, salt: salt)
        for _ in 0..<64 {
            cipher.expand(key: salt)
            cipher.expand(key: password)
        }
        var text = words(Array("OxychromaticBlowfishSwatDynamite".utf8))
        for _ in 0..<64 {
            for index in Swift.stride(from: 0, to: text.count, by: 2) {
                (text[index], text[index + 1]) = cipher.encrypt(text[index], text[index + 1])
            }
        }
        return text.flatMap { word in [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: word >> $0) } }
    }

    private static func words(_ bytes: [UInt8]) -> [UInt32] {
        stride(from: 0, to: bytes.count, by: 4).map { start in
            bytes[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
    }
}

private struct Blowfish {
    /// 18 subkeys followed by four tables of 256.
    private var state = Self.initialState

    mutating func expand(key: [UInt32], salt: [UInt32]? = nil) {
        state.withUnsafeMutableBufferPointer { state in
            for index in 0..<18 { state[index] ^= key[index % key.count] }
            var (left, right): (UInt32, UInt32) = (0, 0)
            var position = 0
            for index in stride(from: 0, to: state.count, by: 2) {
                if let salt {
                    left ^= salt[position % salt.count]
                    right ^= salt[(position + 1) % salt.count]
                    position += 2
                }
                (left, right) = Self.encrypt(left, right, state)
                state[index] = left
                state[index + 1] = right
            }
        }
    }

    mutating func encrypt(_ left: UInt32, _ right: UInt32) -> (UInt32, UInt32) {
        state.withUnsafeMutableBufferPointer { Self.encrypt(left, right, $0) }
    }

    @inline(__always)
    private static func encrypt(_ left: UInt32, _ right: UInt32,
                                _ state: UnsafeMutableBufferPointer<UInt32>) -> (UInt32, UInt32) {
        var (left, right) = (left ^ state[0], right)
        for round in 1...16 {
            let mixed = ((state[18 + Int(left >> 24)] &+ state[274 + Int(left >> 16 & 0xFF)])
                ^ state[530 + Int(left >> 8 & 0xFF)]) &+ state[786 + Int(left & 0xFF)]
            (left, right) = (right ^ mixed ^ state[round], left)
        }
        return (right ^ state[17], left)
    }

    /// Blowfish starts from the binary digits of π after the point, computed here with
    /// Machin's formula, π = 16·atan(1/5) − 4·atan(1/239), in fixed point.
    static let initialState: [UInt32] = {
        let count = 18 + 4 * 256
        // The whole part first, then the digits, then some that absorb the rounding.
        let size = count + 4

        func divide(_ number: inout [UInt32], by divisor: UInt64) {
            var remainder: UInt64 = 0
            for index in number.indices {
                let value = remainder << 32 | UInt64(number[index])
                number[index] = UInt32(value / divisor)
                remainder = value % divisor
            }
        }
        func add(_ number: [UInt32], to sum: inout [UInt32], subtracting: Bool) {
            var carry: Int64 = 0
            for index in number.indices.reversed() {
                let value = Int64(sum[index]) + (subtracting ? -Int64(number[index]) : Int64(number[index])) + carry
                sum[index] = UInt32(truncatingIfNeeded: value)
                carry = value >> 32
            }
        }

        var pi = [UInt32](repeating: 0, count: size)
        for (factor, inverse, negative) in [(UInt32(16), UInt64(5), false), (4, 239, true)] {
            var power = [UInt32](repeating: 0, count: size)
            power[0] = factor
            divide(&power, by: inverse)
            var odd: UInt64 = 1
            while power.contains(where: { $0 != 0 }) {
                var term = power
                divide(&term, by: odd)
                add(term, to: &pi, subtracting: (odd % 4 == 3) != negative)
                divide(&power, by: inverse * inverse)
                odd += 2
            }
        }
        return Array(pi[1...count])
    }()
}
