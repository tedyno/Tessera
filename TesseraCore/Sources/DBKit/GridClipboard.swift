import Foundation

/// Clipboard formatting for the results grid's "Copy" / "Copy as" actions.
/// Pure text generation over materialized cell values (nil = SQL NULL), so the
/// escaping rules are tested here rather than living in the AppKit coordinator.
public enum GridClipboard {
    public enum Format: Sendable { case tsv, csv, json, insert }

    /// The clipboard text for a copied selection.
    ///
    /// `matrix` holds the selected values row by row. TSV honours the exact
    /// (possibly ragged) selection; the structured formats expect rectangular
    /// rows parallel to `columns`, which supply CSV headers, JSON keys/typing
    /// and INSERT column names. `table` names the INSERT target.
    /// Returns nil only when a format cannot represent the input (JSON encoding
    /// failure).
    public static func text(format: Format, columns: [ColumnDescriptor],
                            matrix: [[String?]], table: String,
                            dialect: any SQLDialect) -> String? {
        switch format {
        case .tsv:
            // One cell is copied as it is; in a block, a tab or a line break inside a
            // value would move everything after it.
            if matrix.count == 1, matrix[0].count == 1 { return matrix[0][0] ?? "" }
            return matrix.map { row in
                row.map { tsvField($0 ?? "") }.joined(separator: "\t")
            }.joined(separator: "\n")
        case .csv:
            let header = columns.map { csvField($0.name) }.joined(separator: ",")
            let body = matrix.map { row in
                row.map { csvField($0) }.joined(separator: ",")
            }
            return ([header] + body).joined(separator: "\n")
        case .json:
            let keys = ResultExport.uniqueKeys(columns)
            let objects = matrix.map { row -> [String: Any] in
                var object: [String: Any] = [:]
                for (index, column) in columns.enumerated() where index < row.count {
                    object[keys[index]] = jsonValue(row[index], typeName: column.typeName)
                }
                return object
            }
            guard let data = try? JSONSerialization.data(withJSONObject: objects,
                                                         options: [.prettyPrinted, .sortedKeys]),
                  let string = String(data: data, encoding: .utf8) else { return nil }
            return string
        case .insert:
            let columnList = columns.map { dialect.quoteIfNeeded($0.name) }.joined(separator: ", ")
            return matrix.map { row in
                let values = columns.enumerated().map { index, column in
                    SQLTypes.literal(index < row.count ? row[index] : nil,
                                     typeName: column.typeName, dialect: dialect)
                }.joined(separator: ", ")
                return "INSERT INTO \(table) (\(columnList)) VALUES (\(values));"
            }.joined(separator: "\n")
        }
    }

    /// A JSON value for a cell: `null`, a real number for numeric columns (via
    /// `NSDecimalNumber`, so large int8/numeric keep full precision), else a string.
    static func jsonValue(_ value: String?, typeName: String) -> Any {
        guard let value else { return NSNull() }
        guard SQLTypes.isNumeric(typeName) else { return value }
        if let integer = Int(value) { return integer }
        // POSIX locale so the decimal separator is always ".", not the user's.
        let decimal = NSDecimalNumber(string: value, locale: Locale(identifier: "en_US_POSIX"))
        return decimal == NSDecimalNumber.notANumber ? value : decimal
    }

    static func csvField(_ value: String?) -> String {
        value.map(ResultExport.escapeCSV) ?? ""
    }

    /// Quoted the way spreadsheets do it.
    static func tsvField(_ value: String) -> String {
        guard value.hasPrefix("\"") || value.utf8.contains(where: { $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
        else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The cells of a tab-separated block, from this grid or a spreadsheet: any line
    /// ending, and quoted fields that hold tabs, line breaks and doubled quotes.
    public static func parseTSV(_ text: String) -> [[String]] {
        let scalars = Array(text.unicodeScalars)
        var rows: [[String]] = []
        var row: [String] = []
        var index = 0

        func isEnd(_ at: Int) -> Bool {
            at >= scalars.count || scalars[at] == "\t" || scalars[at] == "\n" || scalars[at] == "\r"
        }
        /// The quoted field starting at `start`, unless the quote is just text.
        func quoted(from start: Int) -> (value: String, end: Int)? {
            var value = String.UnicodeScalarView()
            var at = start + 1
            while at < scalars.count {
                if scalars[at] != "\"" {
                    value.append(scalars[at])
                    at += 1
                } else if at + 1 < scalars.count, scalars[at + 1] == "\"" {
                    value.append("\"")
                    at += 2
                } else {
                    return isEnd(at + 1) ? (String(value), at + 1) : nil
                }
            }
            return nil
        }

        while true {
            if index < scalars.count, scalars[index] == "\"", let field = quoted(from: index) {
                row.append(field.value)
                index = field.end
            } else {
                let start = index
                while !isEnd(index) { index += 1 }
                var value = String.UnicodeScalarView()
                value.append(contentsOf: scalars[start..<index])
                row.append(String(value))
            }
            if index < scalars.count, scalars[index] == "\t" {
                index += 1
                continue
            }
            rows.append(row)
            row = []
            guard index < scalars.count else { break }
            index += scalars[index] == "\r" && index + 1 < scalars.count && scalars[index + 1] == "\n" ? 2 : 1
            if index == scalars.count { break }   // a trailing line break opens no row
        }
        return rows
    }
}
