import Foundation

/// Everything about how an engine's console turns editor text into runnable
/// commands — one strategy object instead of engine checks scattered through
/// the run pipeline. SQL engines share `SQLConsolePipeline`; Redis runs
/// line-based commands and skips every SQL-only scan. Routing each step
/// through here means a non-SQL engine can never silently inherit a step that
/// misreads its syntax (a `:` in a Redis key is not a parameter placeholder).
public protocol ConsolePipeline: Sendable {
    /// The run unit at the cursor (⌘↩): a `;`-delimited statement for SQL, the
    /// current line for Redis.
    func runTarget(in text: String, cursor: Int) -> SQLRunTarget
    /// A whole script's run units, in order.
    func scriptStatements(in text: String) -> [String]
    /// The run units a selection covers, numbered.
    func selectionSteps(in text: String, range: NSRange) -> [SQLBatchStep]
    /// Client-side placeholders whose values must be collected before running.
    func parameterNames(in statement: String) -> [String]
    /// Substitutes collected placeholder values as literals.
    func substituteParameters(in statement: String, values: [String: String]) -> String
    /// Destructive-statement warnings that need explicit confirmation.
    func safetyWarnings(in statement: String) -> [SQLSafety.Warning]
    /// Final rewrite before execution — bare-value auto-quoting for SQL queries (never writes), a
    /// passthrough for engines whose commands must run exactly as typed.
    func rewriteForRun(_ statement: String, completion: SQLCompletionEngine?) -> String
    /// Whether running the statement could change data, as far as its text tells.
    func mayWrite(_ statement: String) -> Bool
    /// Whether the engine produces query plans (drives the Explain UI).
    var supportsExplain: Bool { get }
}

/// The SQL engines' console behavior. The dialect carries the engine's string and
/// comment rules into every scan.
public struct SQLConsolePipeline: ConsolePipeline {
    let engine: DatabaseKind
    let dialect: any SQLDialect
    private var syntax: SQLSyntax { dialect.syntax }

    public init(engine: DatabaseKind, syntax: SQLSyntax? = nil) {
        self.engine = engine
        dialect = engine.dialect(syntax: syntax)
    }

    public func runTarget(in text: String, cursor: Int) -> SQLRunTarget {
        SQLStatements.resolve(sql: text, cursor: cursor, syntax: syntax)
    }

    public func scriptStatements(in text: String) -> [String] {
        SQLScript.statements(in: text, syntax: syntax)
    }

    public func selectionSteps(in text: String, range: NSRange) -> [SQLBatchStep] {
        SQLBatch.steps(in: text, selectedUTF16Range: range, syntax: syntax)
    }

    public func parameterNames(in statement: String) -> [String] {
        QueryParameters.names(in: statement, syntax: syntax)
    }

    public func substituteParameters(in statement: String,
                                     values: [String: String]) -> String {
        QueryParameters.substitute(statement, values: values, dialect: dialect)
    }

    public func safetyWarnings(in statement: String) -> [SQLSafety.Warning] {
        SQLSafety.warnings(in: statement, syntax: syntax)
    }

    public func rewriteForRun(_ statement: String,
                              completion: SQLCompletionEngine?) -> String {
        guard let completion else { return statement }
        return SQLAutoQuote.quoted(statement, scope: completion.statementScope(statement),
                                   dialect: dialect)
    }

    /// Statements that configure the session or steer its transaction.
    private static let sessionKeywords: Set<String> = [
        "SET", "RESET", "USE", "SHOW", "PRAGMA", "BEGIN", "START", "COMMIT", "END", "ROLLBACK",
        "ABORT", "SAVEPOINT", "RELEASE", "DISCARD", "DEALLOCATE", "LISTEN", "UNLISTEN",
    ]

    public func mayWrite(_ statement: String) -> Bool {
        !MCPSQLPolicy.isReadOnly(statement, engine: engine)
            && !Self.sessionKeywords.contains(SQLText.leadingKeyword(statement, syntax: syntax))
    }

    public var supportsExplain: Bool { true }
}

/// Redis: commands are lines, run exactly as typed. No placeholders (colons
/// are key syntax), no SQL safety scan, no plans.
public struct RedisConsolePipeline: ConsolePipeline {
    public init() {}

    public func runTarget(in text: String, cursor: Int) -> SQLRunTarget {
        .statement(RedisCommandLine.commandNearCursor(in: text, cursor: cursor))
    }

    public func scriptStatements(in text: String) -> [String] {
        RedisCommandLine.scriptLines(text)
    }

    public func selectionSteps(in text: String, range: NSRange) -> [SQLBatchStep] {
        guard range.length > 0, let selected = Range(range, in: text) else { return [] }
        return scriptStatements(in: String(text[selected])).enumerated().map {
            SQLBatchStep(number: $0.offset + 1, sql: $0.element)
        }
    }

    public func parameterNames(in statement: String) -> [String] { [] }

    public func substituteParameters(in statement: String,
                                     values: [String: String]) -> String { statement }

    /// FLUSHDB/FLUSHALL wipe the keyspace and get the same confirmation SQL's
    /// TRUNCATE does. A DEL of named keys stays unprompted — like a DELETE with
    /// a WHERE, the command already spells out exactly what it targets.
    public func safetyWarnings(in statement: String) -> [SQLSafety.Warning] {
        guard let name = RedisCommandLine.tokenize(statement)?.first?.uppercased(),
              name == "FLUSHDB" || name == "FLUSHALL" else { return [] }
        return [SQLSafety.Warning(risk: .flush,
                                  statement: statement.trimmingCharacters(in: .whitespaces))]
    }

    public func rewriteForRun(_ statement: String,
                              completion: SQLCompletionEngine?) -> String { statement }

    public func mayWrite(_ statement: String) -> Bool {
        (try? RedisCommandPolicy.classify(statement))?.access == .write
    }

    public var supportsExplain: Bool { false }
}

public extension DatabaseKind {
    /// The console strategy for this engine.
    var consolePipeline: any ConsolePipeline { consolePipeline(syntax: nil) }

    /// The same for one live server, whose settings can change how strings are read.
    func consolePipeline(syntax: SQLSyntax?) -> any ConsolePipeline {
        isKeyValue ? RedisConsolePipeline() : SQLConsolePipeline(engine: self, syntax: syntax)
    }
}
