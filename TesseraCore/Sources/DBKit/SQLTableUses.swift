import Foundation

/// A table a statement reads or writes, and the name the rest of it goes by.
struct SQLTableUse: Equatable {
    var schema: String?
    /// Nil for a source that has no name to look up: a subquery or a function.
    var name: String?
    /// Unquoted, for comparing.
    var alias: String?
    /// The alias the way the statement spells it, quotes included.
    var writtenAlias: String?
    /// UTF-16 offsets from the table name to the end of the alias.
    var range: Range<Int>
    /// Offset of the `SELECT` this source belongs to, so a subquery's tables can be
    /// told from those around it.
    var select: Int?
}

/// Finds the tables of a statement that is still being written. Unlike
/// `SQLTableSources`, which gives up unless it can be certain, this one reports
/// whatever is there.
enum SQLTableUses {

    /// Clause words, so never the name of a table or an alias.
    private static let clauses: Set<String> = [
        "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "CROSS", "FULL",
        "NATURAL", "STRAIGHT_JOIN", "ON", "USING", "GROUP", "ORDER", "LIMIT", "OFFSET", "SET",
        "HAVING", "UNION", "INTERSECT", "EXCEPT", "MINUS", "VALUES", "RETURNING", "FOR",
        "WINDOW", "FETCH", "AS", "WITH", "DEFAULT",
    ]
    /// What else can follow a table without naming it.
    private static let modifiers: Set<String> = [
        "TABLESAMPLE", "LATERAL", "OVERRIDING", "USE", "FORCE", "IGNORE", "PARTITION", "LOCK",
        "INDEXED", "NOT", "QUALIFY",
    ]
    /// Functions that take `FROM` between their arguments.
    private static let fromFunctions: Set<String> = ["EXTRACT", "SUBSTRING", "TRIM", "OVERLAY", "POSITION"]
    private static let listEnds: Set<String> = [
        "WHERE", "GROUP", "ORDER", "HAVING", "LIMIT", "OFFSET", "UNION", "INTERSECT", "EXCEPT",
        "WINDOW", "RETURNING", "FETCH", "FOR", "SET", "VALUES",
    ]

    private struct Level {
        /// A comma here starts another source.
        var inList = false
        var isFunction = false
        var select: Int?
    }

    static func uses(of tokens: [SQLCodeToken], in text: SQLTokens, reserved: Set<String>) -> [SQLTableUse] {
        var uses: [SQLTableUse] = []
        var levels = [Level()]
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            let previous = i > 0 ? tokens[i - 1] : nil
            let top = levels.count - 1
            var expectsSource = false
            i += 1
            if token.isSymbol("(") {
                levels.append(Level(isFunction: previous.map { fromFunctions.contains($0.keyword) } ?? false,
                                    select: levels[top].select))
            } else if token.isSymbol(")") {
                if levels.count > 1 { levels.removeLast() }
            } else if token.isSymbol(",") {
                expectsSource = levels[top].inList
            } else if token.kind == .word, !isMember(tokens, at: i - 1) {
                switch token.keyword {
                case "SELECT":
                    levels[top].select = token.range.lowerBound
                    levels[top].inList = false
                case "FROM":
                    let isComparison = previous?.isWord("DISTINCT") == true && i > 2
                        && tokens[i - 3].isWord("IS", "NOT")
                    guard !levels[top].isFunction, !isComparison else { continue }
                    levels[top].inList = true
                    expectsSource = true
                case "UPDATE":
                    // `FOR UPDATE`, `ON CONFLICT DO UPDATE`, `ON DUPLICATE KEY UPDATE`
                    guard previous?.isWord("FOR", "KEY", "DO") != true else { continue }
                    levels[top].inList = true
                    expectsSource = true
                case "USING":
                    expectsSource = i < tokens.count && !tokens[i].isSymbol("(")
                case "JOIN", "STRAIGHT_JOIN", "INTO":
                    expectsSource = true
                default:
                    if listEnds.contains(token.keyword) { levels[top].inList = false }
                }
            }
            guard expectsSource else { continue }
            while i < tokens.count, tokens[i].isWord("LATERAL", "ONLY") { i += 1 }
            let select = levels[levels.count - 1].select
            // `FROM (a JOIN b …)` only groups; `FROM (SELECT …)` is a source of its own.
            while i + 1 < tokens.count, tokens[i].isSymbol("("), isName(tokens[i + 1]) || tokens[i + 1].isSymbol("(") {
                levels.append(Level(inList: true, select: select))
                i += 1
            }
            guard i < tokens.count else { break }
            if tokens[i].isSymbol("(") {
                uses.append(SQLTableUse(range: tokens[i].range, select: select))
            } else if let (use, end) = source(tokens, at: i, in: text, reserved: reserved,
                                              mayBeFunction: token.keyword != "INTO") {
                uses.append(SQLTableUse(schema: use.schema, name: use.name, alias: use.alias,
                                        writtenAlias: use.writtenAlias, range: use.range, select: select))
                i = end
            }
        }
        return uses
    }

    /// `o.from` names a column. In `select o. from` the name is yet to be typed, and
    /// `from` is the clause.
    private static func isMember(_ tokens: [SQLCodeToken], at index: Int) -> Bool {
        guard index > 0, tokens[index - 1].isSymbol(".") else { return false }
        return tokens[index - 1].range.upperBound == tokens[index].range.lowerBound
            || !clauses.contains(tokens[index].keyword)
    }

    private static func isName(_ token: SQLCodeToken) -> Bool {
        token.name != nil && !(token.kind == .word && clauses.contains(token.keyword))
    }

    private static func source(_ tokens: [SQLCodeToken], at start: Int, in text: SQLTokens,
                               reserved: Set<String>, mayBeFunction: Bool) -> (SQLTableUse, Int)? {
        guard isName(tokens[start]) else { return nil }
        var parts = [tokens[start].name ?? ""]
        var i = start + 1
        while i + 1 < tokens.count, tokens[i].isSymbol("."), let name = tokens[i + 1].name,
              isMember(tokens, at: i + 1) {
            parts.append(name)
            i += 2
        }
        var use = SQLTableUse(schema: parts.dropLast().last, name: parts.last,
                              range: tokens[start].range.lowerBound..<tokens[i - 1].range.upperBound)
        if mayBeFunction, i < tokens.count, tokens[i].isSymbol("(") {
            use.schema = nil
            use.name = nil
            return (use, i)
        }
        let isExplicit = i < tokens.count && tokens[i].isWord("AS")
        let next = isExplicit ? i + 1 : i
        guard next < tokens.count, let alias = tokens[next].name else { return (use, i) }
        let word = tokens[next].kind == .word ? tokens[next].keyword : ""
        guard !clauses.contains(word), isExplicit || !(modifiers.contains(word) || reserved.contains(word))
        else { return (use, i) }
        use.alias = alias
        use.writtenAlias = text.text(tokens[next].range)
        use.range = use.range.lowerBound..<tokens[next].range.upperBound
        return (use, next + 1)
    }

    /// Names defined by `WITH`.
    static func commonTables(of tokens: [SQLCodeToken]) -> [String] {
        guard tokens.contains(where: { $0.isWord("WITH") }) else { return [] }
        return tokens.indices.compactMap { index in
            guard index > 0, isName(tokens[index]), let name = tokens[index].name,
                  tokens[index - 1].isWord("WITH", "RECURSIVE") || tokens[index - 1].isSymbol(","),
                  name.uppercased() != "RECURSIVE" || tokens[index].kind != .word else { return nil }
            var i = index + 1
            if i < tokens.count, tokens[i].isSymbol("(") {
                let depth = tokens[i].depth
                while i < tokens.count, !(tokens[i].isSymbol(")") && tokens[i].depth == depth) { i += 1 }
                i += 1
            }
            guard i < tokens.count, tokens[i].isWord("AS") else { return nil }
            i += 1
            while i < tokens.count, tokens[i].isWord("NOT", "MATERIALIZED") { i += 1 }
            return i < tokens.count && tokens[i].isSymbol("(") ? name : nil
        }
    }
}
