import Foundation

/// Classification of SQL column types, shared by the results grid and the MCP
/// server so both agree on what counts as a number.
public enum SQLTypes {
    /// Column types whose values read as numbers. Exact matches only, so `interval`,
    /// `inet`, or `text` are never caught by a prefix.
    private static let numeric: Set<String> = [
        // PostgreSQL
        "int2", "int4", "int8", "smallint", "integer", "bigint",
        "serial", "bigserial", "smallserial", "serial2", "serial4", "serial8",
        "numeric", "decimal", "real", "double precision", "float4", "float8", "money", "oid",
        // MySQL — the driver maps wire-protocol result types to these
        // information_schema spellings (`MySQLDriver.typeName(for:)`), so results
        // and introspection agree. `bit` is deliberately absent: its values render
        // as binary strings, not bare numbers.
        "int", "tinyint", "mediumint", "float", "double", "year",
        // SQLite declared types not already covered above.
        "unsigned big int",
    ]

    public static func isNumeric(_ typeName: String) -> Bool {
        numeric.contains(typeName.lowercased())
    }

    /// A SQL literal for a cell value: `NULL`, an unquoted number for a numeric column
    /// whose text really is one (`NaN` or `$1.00` must be quoted), else a string.
    public static func literal(_ value: String?, typeName: String, dialect: any SQLDialect) -> String {
        guard let value else { return "NULL" }
        if let special = dialect.specialLiteral(value, typeName: typeName) { return special }
        if isNumeric(typeName), looksNumeric(value) { return value }
        return dialect.stringLiteral(value)
    }

    static func looksNumeric(_ text: String) -> Bool {
        text.range(of: #"^-?\d+(\.\d+)?([eE][+-]?\d+)?$"#, options: .regularExpression) != nil
    }
}
