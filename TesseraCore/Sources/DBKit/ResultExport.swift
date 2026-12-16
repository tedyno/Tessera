import Foundation

/// Serializes a `QueryResult` for saving to a file. Pure, so it can be unit-tested.
public enum ResultExport {
    public enum Format: String, Sendable, CaseIterable {
        case csv, json, xlsx, sql

        public var fileExtension: String { rawValue }

        /// Whether the format is text; `.xlsx` is a binary package.
        public var isText: Bool { self != .xlsx }
    }

    /// The text formats, so a caller cannot ask for a `String` of a binary workbook.
    public enum TextFormat { case csv, json, sql }

    /// Bytes to write for any format. Text formats are UTF-8; `.xlsx` is a workbook.
    /// `table` and `dialect` shape the generated INSERT statements; `table` goes in as
    /// written, so a name that needs quotes arrives quoted.
    public static func data(from result: QueryResult, format: Format,
                            table: String? = nil, dialect: any SQLDialect) throws -> Data {
        switch format {
        case .xlsx:
            return try XLSXWriter.workbook(from: result, sheetName: table ?? "Results")
        case .csv:
            return Data(string(from: result, format: .csv, table: table, dialect: dialect).utf8)
        case .json:
            return Data(string(from: result, format: .json, table: table, dialect: dialect).utf8)
        case .sql:
            return Data(string(from: result, format: .sql, table: table, dialect: dialect).utf8)
        }
    }

    public static func string(from result: QueryResult, format: TextFormat,
                              table: String? = nil, dialect: any SQLDialect) -> String {
        switch format {
        case .csv: csv(result)
        case .json: json(result)
        case .sql: inserts(result, table: table ?? dialect.quote("table"), dialect: dialect)
        }
    }

    /// One INSERT per row. Numeric columns stay unquoted; SQL NULL is written as NULL.
    public static func inserts(_ result: QueryResult, table: String,
                               dialect: any SQLDialect) -> String {
        guard !result.columns.isEmpty else { return "" }
        let columnList = result.columns.map { dialect.quoteIfNeeded($0.name) }.joined(separator: ", ")
        return result.rows.map { row in
            let values = result.columns.enumerated().map { index, column -> String in
                let text = index < row.count ? row[index].text : nil
                return SQLTypes.literal(text, typeName: column.typeName, dialect: dialect)
            }.joined(separator: ", ")
            return "INSERT INTO \(table) (\(columnList)) VALUES (\(values));"
        }.joined(separator: "\n")
    }

    /// RFC 4180-style CSV: header row, fields quoted when they contain a comma,
    /// quote, or newline (embedded quotes doubled). SQL NULL becomes an empty field.
    public static func csv(_ result: QueryResult) -> String {
        var lines: [String] = [result.columns.map { escapeCSV($0.name) }.joined(separator: ",")]
        for row in result.rows {
            let fields = result.columns.indices.map { index -> String in
                let text = index < row.count ? row[index].text : nil
                return escapeCSV(text ?? "")
            }
            lines.append(fields.joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    /// An array of objects keyed by column name; SQL NULL becomes JSON null.
    public static func json(_ result: QueryResult) -> String {
        guard !result.rows.isEmpty else { return "[]" }
        let keys = uniqueKeys(result.columns).map(jsonString)
        return "[\n" + result.rows.map { jsonObject($0, keys: keys) }.joined(separator: ",\n") + "\n]"
    }

    /// One row as an indented object; `keys` are already JSON strings.
    static func jsonObject(_ row: [Cell], keys: [String]) -> String {
        guard !keys.isEmpty else { return "  {}" }
        let members = keys.enumerated().map { index, key in
            let text = index < row.count ? row[index].text : nil
            return "    \(key): \(text.map(jsonString) ?? "null")"
        }
        return "  {\n" + members.joined(separator: ",\n") + "\n  }"
    }

    static func jsonString(_ text: String) -> String {
        var output = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                output += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default: output.unicodeScalars.append(scalar)
            }
        }
        return output + "\""
    }

    /// JSON object keys for the columns. A join often returns two columns called `id`;
    /// the second becomes `id_2`, because a repeated key would silently drop one.
    static func uniqueKeys(_ columns: [ColumnDescriptor]) -> [String] {
        var taken = Set(columns.map(\.name))
        var seen = Set<String>()
        return columns.map { column in
            if seen.insert(column.name).inserted { return column.name }
            var suffix = 2
            while !taken.insert("\(column.name)_\(suffix)").inserted { suffix += 1 }
            return "\(column.name)_\(suffix)"
        }
    }

    static func escapeCSV(_ field: String) -> String {
        // By byte: `\r\n` is one `Character`, equal to neither `\r` nor `\n`.
        guard field.utf8.contains(where: { $0 == 0x2C || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D })
        else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
