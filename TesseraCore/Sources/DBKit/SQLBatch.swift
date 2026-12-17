import Foundation

/// One statement of a selection run, with whatever came back for it. Steps are
/// built before anything executes, so the list the user confirms is exactly the
/// list that runs.
/// Not `Equatable`: it carries a `QueryResult`, whose cells are not comparable and
/// would be pointless to compare anyway — steps are identified by `number`.
public struct SQLBatchStep: Identifiable, Sendable {
    /// Position in the batch, 1-based — this is what the user sees in the list.
    public let number: Int
    public let sql: String
    public var result: QueryResult?
    public var elapsedMS: Int?
    public var errorMessage: String?
    /// False until the runner reaches it, so a batch stopped by an error shows
    /// plainly which statements never ran.
    public var didRun = false

    public var id: Int { number }

    public init(number: Int, sql: String) {
        self.number = number
        self.sql = sql
    }

    /// Leading keyword plus a condensed one-line preview, for the batch list.
    public var label: String { SQLBatch.label(for: sql) }

    /// What the row shows on the right: rows returned, or rows affected.
    public var outcome: Outcome {
        if let errorMessage { return .failed(errorMessage) }
        guard didRun else { return .pending }
        guard let result else { return .ok }
        if result.returnsRows { return .rows(result.rows.count) }
        return .affected(result.rowsAffected ?? 0)
    }

    public enum Outcome: Equatable, Sendable {
        case pending
        case ok
        case rows(Int)
        case affected(Int)
        case failed(String)
    }
}

/// Turns an editor selection into the list of statements it covers.
public enum SQLBatch {

    /// Statements fully or partly covered by `selection`, in order.
    ///
    /// The selection is taken literally — whatever the user highlighted is what
    /// runs, split on statement boundaries. A selection that lands inside a single
    /// statement yields that one fragment, which keeps "select a bit and run it"
    /// working exactly as it does today.
    public static func statements(in sql: String, selectedUTF16Range range: NSRange,
                                  syntax: SQLSyntax) -> [String] {
        guard range.length > 0, let swiftRange = Range(range, in: sql) else { return [] }
        return SQLScript.statements(in: String(sql[swiftRange]), syntax: syntax)
    }

    /// Numbered steps for a selection, ready to confirm and run.
    public static func steps(in sql: String, selectedUTF16Range range: NSRange,
                             syntax: SQLSyntax) -> [SQLBatchStep] {
        statements(in: sql, selectedUTF16Range: range, syntax: syntax).enumerated().map {
            SQLBatchStep(number: $0.offset + 1, sql: $0.element)
        }
    }

    /// One condensed line for the batch list: runs of whitespace collapsed, so a
    /// statement formatted across ten lines still reads as a single row. Comments ahead
    /// of the statement would fill it and hide what is about to run.
    public static func label(for sql: String, limit: Int = 60) -> String {
        let flat = withoutLeadingComments(sql).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit - 1)) + "…"
    }

    private static func withoutLeadingComments(_ sql: String) -> Substring {
        var rest = sql.drop(while: \.isWhitespace)
        while true {
            if rest.hasPrefix("--") {
                rest = rest.drop { !$0.isNewline }
            } else if rest.hasPrefix("/*"), !rest.hasPrefix("/*!"), !rest.hasPrefix("/*M!"), let end = rest.range(of: "*/") {
                rest = rest[end.upperBound...]
            } else {
                return rest.isEmpty ? sql[...] : rest
            }
            rest = rest.drop(while: \.isWhitespace)
        }
    }
}
