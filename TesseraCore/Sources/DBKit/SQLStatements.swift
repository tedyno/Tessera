import Foundation

public struct RunChoice: Equatable, Sendable {
    public var subselect: String
    public var statement: String
    public init(subselect: String, statement: String) {
        self.subselect = subselect
        self.statement = statement
    }
}

public enum SQLRunTarget: Equatable, Sendable {
    /// A single unambiguous statement to run. Empty when the text holds none.
    case statement(String)
    /// The cursor sits inside a subselect — ask the user which to run.
    case ambiguous(RunChoice)
}

/// Splits SQL text into statements and resolves which one a cursor is in. All offsets
/// are UTF-16 units, the editor's own.
///
/// Everything that needs a statement boundary — the editor's highlight, ⌘↩, a script
/// run, the safety check — uses this one split, so what is shown, what is checked and
/// what runs can't disagree.
public enum SQLStatements {

    struct Statement {
        /// From the end of the previous terminator up to this one.
        var range: Range<Int>
        /// False for nothing but whitespace and comments.
        var hasCode: Bool
    }

    /// Routines whose body is a `BEGIN … END` block full of semicolons.
    private static let routineKinds: Set<String> = ["TRIGGER", "PROCEDURE", "FUNCTION", "EVENT", "PACKAGE"]
    private static let objectKinds: Set<String> = routineKinds.union([
        "TABLE", "VIEW", "INDEX", "SCHEMA", "DATABASE", "SEQUENCE", "TYPE", "ROLE", "USER",
        "EXTENSION", "DOMAIN", "MATERIALIZED", "UNIQUE", "VIRTUAL", "POLICY", "RULE", "SERVER",
    ])
    /// `END IF`, `END LOOP`, … close something other than a `BEGIN` or `CASE`.
    private static let otherBlocks: Set<String> = ["IF", "LOOP", "WHILE", "REPEAT", "FOR"]

    static func split(_ source: SQLTokens) -> [Statement] {
        var statements: [Statement] = []
        var start = 0
        var hasCode = false
        var block = BlockTracker()

        func close(at end: Int, next: Int) {
            statements.append(Statement(range: start..<end, hasCode: hasCode))
            start = next
            hasCode = false
            block = BlockTracker()
        }

        for token in source.tokens {
            switch token.kind {
            case .terminator:
                let isSemicolon = token.range.count == 1
                    && source.units[token.range.lowerBound] == 59
                // A redefined delimiter always ends the statement; that is its job.
                if isSemicolon, block.isOpen { block.seeOther(); continue }
                close(at: token.range.lowerBound, next: token.range.upperBound)
            case .delimiterCommand:
                // Not a statement: the next one starts after the line.
                start = token.range.upperBound
            case .comment, .executableCommentMark:
                continue
            case .word:
                hasCode = true
                block.see(source.text(token).uppercased())
            default:
                hasCode = true
                block.seeOther()
            }
        }
        statements.append(Statement(range: start..<source.units.count, hasCode: hasCode))
        return statements
    }

    /// Follows `BEGIN … END` nesting inside a `CREATE TRIGGER/PROCEDURE/…`.
    private struct BlockTracker {
        private enum Header { case start, create, routine, anonymous, other }
        private var header = Header.start
        private var depth = 0
        private var previous = ""
        /// The last END took a level off, which an `IF` right after it takes back.
        private var endClosedLevel = false

        var isOpen: Bool { depth > 0 }

        mutating func seeOther() {
            if header == .start || header == .anonymous { header = .other }
            previous = ""
        }

        mutating func see(_ word: String) {
            defer { previous = word }
            switch header {
            case .start:
                if word == "CREATE" || word == "ALTER" { header = .create }
                else if word == "BEGIN" { header = .anonymous }
                else { header = .other }
            case .anonymous:
                // MariaDB's `BEGIN NOT ATOMIC … END`; a plain BEGIN opens a transaction.
                if word == "ATOMIC", previous == "NOT" { header = .routine; depth = 1 }
                else if word != "NOT" { header = .other }
            case .create:
                if SQLStatements.objectKinds.contains(word) {
                    header = SQLStatements.routineKinds.contains(word) ? .routine : .other
                }
            case .routine:
                if previous == "END" {
                    // `END CASE` was already counted by its END.
                    if word == "CASE" { return }
                    if SQLStatements.otherBlocks.contains(word) {
                        if endClosedLevel { depth += 1 }
                        return
                    }
                }
                switch word {
                case "BEGIN": depth += 1
                case "CASE" where depth > 0: depth += 1
                case "END":
                    endClosedLevel = depth > 0
                    if endClosedLevel { depth -= 1 }
                default: break
                }
            case .other:
                break
            }
        }
    }

    // MARK: Run target

    public static func resolve(sql: String, cursor: Int, syntax: SQLSyntax) -> SQLRunTarget {
        let source = SQLTokens(sql, syntax: syntax)
        let statements = split(source)
        let position = min(max(cursor, 0), source.units.count)
        guard let index = runIndex(at: position, in: statements) else { return .statement("") }
        let range = statements[index].range
        let statement = source.text(range).trimmingCharacters(in: .whitespacesAndNewlines)

        if let subselect = enclosingSubselect(source, in: range, cursor: position),
           !subselect.isEmpty, subselect.count < statement.count {
            return .ambiguous(RunChoice(subselect: subselect, statement: statement))
        }
        return .statement(statement)
    }

    /// The statement ⌘↩ runs. On a blank line or a comment after the last `;` that is
    /// the statement just finished — never the whole document.
    private static func runIndex(at cursor: Int, in statements: [Statement]) -> Int? {
        let index = statements.indices.dropLast().first {
            cursor <= statements[$0 + 1].range.lowerBound
        } ?? statements.count - 1
        if statements[index].hasCode { return index }
        return statements[..<index].lastIndex(where: \.hasCode)
            ?? statements[index...].firstIndex(where: \.hasCode)
    }

    /// The innermost parenthesized `SELECT …` that encloses the cursor, if any.
    private static func enclosingSubselect(_ source: SQLTokens, in range: Range<Int>,
                                           cursor: Int) -> String? {
        let code = source.code(in: range)
        var open: [Int] = []
        var best: Range<Int>?
        for (index, token) in code.enumerated() {
            if token.isSymbol("(") {
                open.append(index)
            } else if token.isSymbol(")"), let start = open.popLast() {
                let inner = code[start].range.upperBound..<token.range.lowerBound
                guard code[start].range.lowerBound < cursor, cursor <= token.range.lowerBound,
                      start + 1 < index, code[start + 1].isWord("SELECT") else { continue }
                if best.map({ inner.lowerBound > $0.lowerBound }) ?? true { best = inner }
            }
        }
        return best.map { source.text($0).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: Editor ranges

    /// Every statement of a document, computed once per edit, so moving the caret
    /// doesn't rescan the text.
    public struct Outline: Equatable, Sendable {
        let ranges: [NSRange]
        let hasCode: [Bool]

        /// The range ⌘↩ would run with the caret at `cursor` — same rule as `resolve`.
        /// Nil when the document holds no statement.
        public func range(at cursor: Int) -> NSRange? {
            let statements = zip(ranges, hasCode).map {
                Statement(range: $0.lowerBound..<$0.upperBound, hasCode: $1)
            }
            return SQLStatements.runIndex(at: max(cursor, 0), in: statements).map { ranges[$0] }
        }

        public var statementCount: Int { hasCode.count(where: { $0 }) }
        public static let empty = Outline(ranges: [], hasCode: [])
    }

    public static func outline(of sql: String, syntax: SQLSyntax) -> Outline {
        let statements = split(SQLTokens(sql, syntax: syntax))
        return Outline(ranges: statements.map { NSRange($0.range) }, hasCode: statements.map(\.hasCode))
    }
}
