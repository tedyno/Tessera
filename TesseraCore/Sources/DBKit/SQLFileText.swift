import Foundation

/// Reads the text of a `.sql` file whatever tool saved it.
public enum SQLFileText {
    /// UTF-8 unless the file says otherwise, by a byte order mark or by not being valid
    /// UTF-8. What is left is taken as Windows-1252, where every byte stands for
    /// something, so the ASCII that SQL is made of survives.
    public static func decode(_ data: Data) -> String {
        let marks: [(mark: [UInt8], encoding: String.Encoding)] = [
            ([0xEF, 0xBB, 0xBF], .utf8), ([0xFF, 0xFE], .utf16LittleEndian), ([0xFE, 0xFF], .utf16BigEndian),
        ]
        for (mark, encoding) in marks where data.starts(with: mark) {
            if let text = String(data: data.dropFirst(mark.count), encoding: encoding) { return text }
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }
}
