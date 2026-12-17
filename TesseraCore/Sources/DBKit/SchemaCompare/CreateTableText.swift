import Foundation

/// The parts of a `CREATE TABLE` statement that no catalog repeats: SQLite keeps checks,
/// collations and generated expressions only in the statement itself.
struct CreateTableText {
    struct Item {
        /// The column's name, nil for a table constraint.
        let column: String?
        let text: String
        fileprivate let tokens: [SQLCodeToken]
    }

    private let source: SQLTokens
    let items: [Item]
    /// What follows the closing parenthesis.
    let options: String

    private static let constraintWords: Set<String> = ["CONSTRAINT", "PRIMARY", "UNIQUE", "CHECK", "FOREIGN"]

    /// Nil for `CREATE TABLE … AS SELECT` and other statements without a column list.
    init?(_ sql: String, syntax: SQLSyntax) {
        let source = SQLTokens(sql, syntax: syntax)
        let code = source.code()
        guard let open = code.firstIndex(where: { $0.isSymbol("(") }) else { return nil }
        var items: [Item] = []
        var current: [SQLCodeToken] = []
        var close: Int?
        func finish(_ tokens: [SQLCodeToken]) {
            guard let first = tokens.first, let last = tokens.last else { return }
            let isConstraint = first.kind == .word && Self.constraintWords.contains(first.keyword)
            items.append(Item(column: isConstraint ? nil : first.name ?? Self.stringName(source.text(first.range)),
                              text: source.text(first.range.lowerBound..<last.range.upperBound), tokens: tokens))
        }
        for index in (open + 1)..<max(code.count, open + 1) {
            let token = code[index]
            if token.depth == 0 { close = index; break }
            if token.depth == 1, token.isSymbol(",") {
                finish(current)
                current = []
            } else {
                current.append(token)
            }
        }
        guard let close else { return nil }
        finish(current)
        self.source = source
        self.items = items
        let rest = code[(close + 1)...]
        options = rest.map { source.text($0.range).uppercased() }.joined(separator: " ")
            .replacingOccurrences(of: " , ", with: ", ")
    }

    /// SQLite takes a column named by a string literal.
    private static func stringName(_ text: String) -> String? {
        guard text.count > 1, text.hasPrefix("'"), text.hasSuffix("'") else { return nil }
        return text.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
    }

    func item(forColumn name: String) -> Item? {
        items.first { $0.column?.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// The expressions of every `CHECK (…)`, the columns' own included.
    var checks: [String] {
        items.flatMap { item in
            item.tokens.indices.compactMap { index in
                item.tokens[index].isWord("CHECK") && item.tokens[index].depth == 1
                    ? parenthesized(after: index, in: item.tokens) : nil
            }
        }
    }

    func generatedExpression(ofColumn name: String) -> String? {
        guard let item = item(forColumn: name) else { return nil }
        return item.tokens.indices.lazy.compactMap { index in
            item.tokens[index].isWord("AS") && item.tokens[index].depth == 1
                ? parenthesized(after: index, in: item.tokens) : nil
        }.first
    }

    func collation(ofColumn name: String) -> String? {
        guard let item = item(forColumn: name),
              let index = item.tokens.firstIndex(where: { $0.isWord("COLLATE") && $0.depth == 1 }),
              index + 1 < item.tokens.count else { return nil }
        return item.tokens[index + 1].name?.uppercased()
    }

    private func parenthesized(after index: Int, in tokens: [SQLCodeToken]) -> String? {
        guard index + 1 < tokens.count, tokens[index + 1].isSymbol("(") else { return nil }
        let open = tokens[index + 1]
        guard let close = tokens[(index + 2)...].first(where: { $0.isSymbol(")") && $0.depth == open.depth })
        else { return nil }
        return source.text(open.range.upperBound..<close.range.lowerBound).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Equal definitions may read differently: SQLite keeps the text somebody typed, with its
/// own case, spacing, comments and quoting, and the other servers print some expressions
/// another way once they have been through a dump or a script.
enum SQLCanonicalText {
    static func isSame(_ left: String?, _ right: String?, engine: DatabaseKind) -> Bool {
        if left == right { return true }
        guard let left, let right else { return false }
        return key(left, engine: engine) == key(right, engine: engine)
    }

    /// Equal for definitions that mean the same.
    static func key(_ sql: String, engine: DatabaseKind) -> [String] {
        switch engine {
        case .sqlite: return canonical(sql)
        // Taking the text apart is only worth it where there is something to even out.
        case .postgres where sql.contains("ARRAY["): return castingEachElement(tokens(sql, syntax: engine.dialect.syntax))
        case .mysql, .mariadb:
            guard sql.contains("-") || sql.contains("'") else { return [sql] }
            return withoutNoise(tokens(sql, syntax: engine.dialect.syntax))
        default: return [sql]
        }
    }

    static func canonical(_ sql: String) -> [String] {
        let source = SQLTokens(sql, syntax: .sqlite)
        return source.code().map { token in
            switch token.kind {
            case .word, .quotedIdentifier: token.name?.lowercased() ?? ""
            default: source.text(token.range)
            }
        }
    }

    private static func tokens(_ sql: String, syntax: SQLSyntax) -> [String] {
        let source = SQLTokens(sql, syntax: syntax)
        return source.code().map { source.text($0.range) }
    }

    /// `x IN ('a', 'b')` on a varchar prints as `(ARRAY['a', 'b'])::text[]`, and when that is
    /// read back as `ARRAY['a'::text, 'b'::text]`, so a copy never matched its original.
    private static func castingEachElement(_ tokens: [String]) -> [String] {
        var result: [String] = [], index = 0
        while index < tokens.count {
            guard tokens[index...].starts(with: ["(", "ARRAY", "["]), let cast = arrayCast(tokens, at: index) else {
                result.append(tokens[index])
                index += 1
                continue
            }
            result += ["ARRAY", "["]
            result += cast.elements.map { ["("] + $0 + [")"] + cast.type }.joined(separator: [","])
            result.append("]")
            index = cast.end
        }
        return result
    }

    /// `(ARRAY[…])::type[]`: the elements, the `::type`, and where it ends.
    private static func arrayCast(_ tokens: [String], at start: Int) -> (elements: [[String]], type: [String], end: Int)? {
        var elements: [[String]] = [[]], depth = 0, index = start + 3
        while index < tokens.count {
            let token = tokens[index]
            if depth == 0, token == "]" { break }
            if token == "(" || token == "[" { depth += 1 }
            if token == ")" || token == "]" { depth -= 1 }
            if depth == 0, token == "," { elements.append([]) } else { elements[elements.count - 1].append(token) }
            index += 1
        }
        guard index + 2 < tokens.count, tokens[index + 1] == ")", tokens[index + 2].hasPrefix(":"),
              let bracket = tokens[(index + 2)...].firstIndex(of: "["), bracket + 1 < tokens.count, tokens[bracket + 1] == "]",
              !tokens[(index + 2)..<bracket].contains(where: { [")", ",", "("].contains($0) }) else { return nil }
        return (elements, Array(tokens[(index + 2)..<bracket]), bracket + 2)
    }

    /// MySQL prints `-9` as `-(9)` every other time, and a string with the character set of
    /// the client that happened to write it.
    private static func withoutNoise(_ tokens: [String]) -> [String] {
        var result: [String] = []
        for (index, token) in tokens.enumerated() {
            let next = index + 1 < tokens.count ? tokens[index + 1] : ""
            if next.hasPrefix("'"), ["_utf8mb4", "_utf8mb3", "_utf8"].contains(token.lowercased()) { continue }
            if token == ")", result.count > 2, result[result.count - 2] == "(", result[result.count - 3] == "-",
               result[result.count - 1].first?.isNumber ?? false {
                result.remove(at: result.count - 2)
                continue
            }
            result.append(token)
        }
        return result
    }
}
