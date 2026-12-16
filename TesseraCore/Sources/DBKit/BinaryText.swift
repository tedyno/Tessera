import Foundation

/// How raw bytes are shown where an engine has no text form of its own.
public enum BinaryText {
    private static let digits = Array("0123456789abcdef".utf8)

    /// `0x0aff`
    public static func hex<Bytes: Sequence>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        var output = Array("0x".utf8)
        output.reserveCapacity(2 + bytes.underestimatedCount * 2)
        for byte in bytes {
            output.append(digits[Int(byte >> 4)])
            output.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: output, as: UTF8.self)
    }
}
