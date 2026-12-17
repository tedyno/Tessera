import Foundation

/// One column as `SHOW CREATE TABLE` prints it. MySQL's `MODIFY COLUMN` replaces the
/// whole definition, so changing one thing about a column means repeating the rest —
/// what is left out (a default, `AUTO_INCREMENT`, a comment) is gone.
public struct MySQLColumnDefinition: Equatable, Sendable {
    /// `decimal(10,2) unsigned`
    public let type: String
    /// `CHARACTER SET … COLLATE …`, only of text types.
    let charset: String
    /// Everything else, without the `NULL` or `NOT NULL`.
    let attributes: String
    let isNullable: Bool
    let defaultsToNull: Bool

    /// Nil when `createTable` has no such column.
    public init?(createTable: String, column: String, syntax: SQLSyntax) {
        let source = SQLTokens(createTable, syntax: syntax)
        let code = source.code()
        guard let open = code.firstIndex(where: { $0.isSymbol("(") }) else { return nil }
        let depth = code.index(after: open) < code.endIndex ? code[open + 1].depth : 0
        guard let name = code.indices.first(where: {
            $0 > open && code[$0].depth == depth && code[$0].kind == .quotedIdentifier && code[$0].name == column
                && (code[$0 - 1].isSymbol(",") || $0 - 1 == open)
        }) else { return nil }
        let next = code.indices.first {
            $0 > name && (code[$0].depth == depth && code[$0].isSymbol(",") || code[$0].depth < depth)
        }
        let end = next ?? code.endIndex
        let tokens = Array(code[(name + 1)..<end])
        guard !tokens.isEmpty else { return nil }
        // The raw text up to the comma, so that a `/*!80023 INVISIBLE */` stays.
        let limit = next.map { code[$0].range.lowerBound } ?? source.units.count

        var index = 1
        func at(_ position: Int) -> SQLCodeToken? { position < tokens.count ? tokens[position] : nil }
        if at(index)?.isSymbol("(") == true {
            index += 1
            while let token = at(index), !(token.isSymbol(")") && token.depth == tokens[1].depth) { index += 1 }
            index += 1
        }
        while at(index)?.isWord("UNSIGNED", "ZEROFILL") == true { index += 1 }
        let typeEnd = tokens[min(index, tokens.count) - 1].range.upperBound
        type = source.text(tokens[0].range.lowerBound..<typeEnd)
        while let token = at(index) {
            if token.isWord("CHARACTER"), at(index + 1)?.isWord("SET") == true { index += 3 }
            else if token.isWord("COLLATE") { index += 2 }
            else { break }
        }
        let charsetEnd = max(typeEnd, tokens[min(index, tokens.count) - 1].range.upperBound)
        charset = source.text(typeEnd..<charsetEnd).trimmingCharacters(in: .whitespaces)

        var nullable = true
        var nullDefault = false
        var rest = ""
        var kept = charsetEnd
        while let token = at(index) {
            if token.depth == tokens[0].depth {
                if token.isWord("NOT"), let null = at(index + 1), null.isWord("NULL") {
                    nullable = false
                    rest += source.text(kept..<token.range.lowerBound)
                    kept = null.range.upperBound
                    index += 1
                } else if token.isWord("DEFAULT"), let null = at(index + 1), null.isWord("NULL") {
                    nullDefault = true
                    rest += source.text(kept..<token.range.lowerBound)
                    kept = null.range.upperBound
                    index += 1
                } else if token.isWord("NULL") {
                    rest += source.text(kept..<token.range.lowerBound)
                    kept = token.range.upperBound
                }
            }
            index += 1
        }
        rest += source.text(kept..<limit)
        attributes = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        isNullable = nullable
        defaultsToNull = nullDefault
    }

    private static let textTypes = ["char", "varchar", "tinytext", "text", "mediumtext", "longtext", "enum", "set"]

    /// The definition with a new type or nullability, everything else as it was.
    func modified(type newType: String? = nil, isNullable newNullable: Bool? = nil) -> String {
        let type = newType ?? type
        let isNullable = newNullable ?? isNullable
        let family = type.lowercased().prefix { $0.isLetter }
        let lowered = type.lowercased()
        let keepsCharset = Self.textTypes.contains(String(family))
            && !lowered.contains("collate") && !lowered.contains("character set")
        // A generated column says whether it may be NULL after its expression, and MariaDB
        // doesn't let it say so at all.
        if attributes.uppercased().hasPrefix("GENERATED ") || attributes.uppercased().hasPrefix("AS ") {
            return [type, keepsCharset ? charset : "", attributes, isNullable ? "" : "NOT NULL"]
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        return [type, keepsCharset ? charset : "", isNullable ? "NULL" : "NOT NULL",
                defaultsToNull && isNullable ? "DEFAULT NULL" : "", attributes]
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
}
