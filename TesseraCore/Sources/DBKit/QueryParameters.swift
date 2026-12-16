import Foundation

/// Client-side named parameters (`:from`, `:user_id`) in hand-written SQL. Values are
/// substituted as literals before the SQL leaves the app — the server never sees the
/// `:name` syntax.
public enum QueryParameters {
    /// Placeholder names in first-appearance order, deduplicated.
    public static func names(in sql: String, syntax: SQLSyntax) -> [String] {
        var seen = Set<String>()
        return placeholders(in: SQLTokens(sql, syntax: syntax)).map(\.name)
            .filter { seen.insert($0).inserted }
    }

    /// Replaces every placeholder with a literal from `values`.
    public static func substitute(_ sql: String, values: [String: String],
                                  dialect: any SQLDialect) -> String {
        let source = SQLTokens(sql, syntax: dialect.syntax)
        var output = ""
        var copied = 0
        for placeholder in placeholders(in: source) {
            guard let value = values[placeholder.name] else { continue }
            output += source.text(copied..<placeholder.range.lowerBound)
            output += literal(for: value, dialect: dialect)
            copied = placeholder.range.upperBound
        }
        return output + source.text(copied..<source.units.count)
    }

    /// Empty and "NULL" run as SQL NULL, plain numbers stay unquoted,
    /// everything else becomes a quoted (escaped) string literal.
    public static func literal(for value: String, dialect: any SQLDialect) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.uppercased() == "NULL" { return "NULL" }
        // Strict SQL-number shape — `Double()` would also wave through
        // strtod spellings like "-inf", "0x1F" or "1e999".
        if trimmed.wholeMatch(of: /[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?/) != nil {
            return trimmed
        }
        return dialect.stringLiteral(value)
    }

    /// A lone colon touching the word after it and nothing before it. That leaves out
    /// `x::int` casts and the bounds of an array slice (`tags[1:n]`).
    private static func placeholders(in source: SQLTokens) -> [(name: String, range: Range<Int>)] {
        let code = source.code()
        var result: [(name: String, range: Range<Int>)] = []
        for (index, colon) in code.enumerated() where colon.isSymbol(":") && index + 1 < code.count {
            let word = code[index + 1]
            guard word.kind == .word, word.range.lowerBound == colon.range.upperBound,
                  let name = word.name else { continue }
            if index > 0, code[index - 1].range.upperBound == colon.range.lowerBound {
                let previous = code[index - 1]
                guard previous.kind == .symbol, ![":", "]", ")"].contains(previous.keyword) else { continue }
            }
            result.append((name, colon.range.lowerBound..<word.range.upperBound))
        }
        return result
    }
}
