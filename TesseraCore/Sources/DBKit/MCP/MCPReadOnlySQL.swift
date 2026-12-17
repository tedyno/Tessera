import Foundation

/// Classifies a statement arriving from an MCP client (i.e. an LLM) as read-only or
/// writing. Reads run straight through; writes need explicit human approval, and are
/// refused outright on a connection the user marked read-only.
///
/// Read-only is decided by a **whitelist** — only known read shapes with no writing
/// keywords qualify. Anything else counts as a write, so an unfamiliar or obfuscated
/// statement errs towards asking the user rather than silently running.
///
/// This is the first of two checks: a read also runs through
/// a read-only `dedicatedSession`, where the server refuses to write. What no server
/// refuses in a read-only transaction — `INTO OUTFILE`, functions with side effects —
/// has to be caught here.
public enum MCPSQLPolicy {
    public enum Access: Equatable, Sendable {
        case readOnly
        /// Writes, DDL, or anything not provably read-only.
        case write
    }

    public struct Rejection: Error, Equatable, Sendable {
        public let reason: String
        public init(_ reason: String) { self.reason = reason }
    }

    /// Statement kinds that only read.
    private static let readOnlyStarts: Set<String> = [
        "SELECT", "WITH", "EXPLAIN", "SHOW", "TABLE", "VALUES", "DESCRIBE", "DESC",
    ]

    /// Keywords that mean the statement writes, changes structure, or escapes to the
    /// filesystem (`SELECT … INTO OUTFILE`, `COPY … TO PROGRAM`).
    private static let writeKeywords: Set<String> = [
        "INSERT", "UPDATE", "DELETE", "MERGE", "UPSERT", "REPLACE",
        "DROP", "CREATE", "ALTER", "TRUNCATE", "RENAME",
        "GRANT", "REVOKE", "COPY", "INTO", "CALL", "EXECUTE", "PREPARE",
        "LOCK", "VACUUM", "REINDEX", "REFRESH", "ATTACH", "LOAD", "HANDLER",
    ]

    /// Functions that write, most of them outside the transaction, so a read-only one
    /// doesn't stop them. A trailing `*` matches any name with that prefix.
    private static let sideEffectFunctions: [String] = [
        "dblink*", "lo_*", "nextval", "setval", "pg_terminate_backend", "pg_cancel_backend",
        "pg_reload_conf", "pg_rotate_logfile", "pg_file_*", "pg_promote", "pg_switch_wal",
        "pg_create_restore_point", "pg_backup_start", "pg_backup_stop", "pg_start_backup",
        "pg_stop_backup", "pg_logical_*", "pg_replication_*", "pg_stat_reset*",
        "pg_advisory_lock*", "pg_try_advisory_lock*", "get_lock", "load_extension", "sys_exec",
        "sys_eval",
    ]

    private static let transactionKeywords: Set<String> = [
        "COMMIT", "END", "ROLLBACK", "ABORT", "SAVEPOINT", "RELEASE",
    ]

    /// The single statement plus how it must be treated. Multiple statements are
    /// refused so `SELECT 1; DROP TABLE t` can't hide a write behind a read.
    public static func classify(_ sql: String, engine: DatabaseKind) throws
        -> (statement: String, access: Access) {
        if engine.isKeyValue { return try RedisCommandPolicy.classify(sql) }
        let syntax = engine.dialect.syntax
        let statements = SQLScript.statements(in: sql, syntax: syntax)
        guard !statements.isEmpty else { throw Rejection("The query is empty.") }
        guard statements.count == 1 else {
            throw Rejection("Only a single statement is allowed (got \(statements.count)).")
        }
        let statement = statements[0]
        let code = SQLTokens(statement, syntax: syntax).code()
        // `DELIMITER` can make a statement out of what is none read on its own, a lone `;`.
        guard let first = code.first else { throw Rejection("The query is empty.") }
        let isTransactionControl = transactionKeywords.contains(first.keyword)
            || (first.isWord("START") && code.dropFirst().first?.isWord("TRANSACTION") == true)
            || (first.isWord("BEGIN") && code.dropFirst().first?.isWord("NOT") != true)
        guard !isTransactionControl else {
            throw Rejection("Each call runs on its own connection, so a transaction can't span calls.")
        }
        // Where a literal ends depends on server settings we can't see from here. The
        // statement has to be a read under every reading of it.
        let isRead = syntax.variants.allSatisfy { isReadOnly(statement, syntax: $0) }
        return (statement, isRead ? .readOnly : .write)
    }

    private static func isReadOnly(_ statement: String, syntax: SQLSyntax) -> Bool {
        let source = SQLTokens(statement, syntax: syntax)
        // Whether `/*!99999 … */` runs depends on the server's version.
        guard !source.tokens.contains(where: { $0.kind == .executableCommentMark }),
              SQLStatements.split(source).count(where: \.hasCode) == 1 else { return false }
        let code = source.code()
        guard let first = code.first(where: { !$0.isSymbol("(") }),
              readOnlyStarts.contains(first.keyword),
              !code.contains(where: { $0.kind == .word && writeKeywords.contains($0.keyword) })
        else { return false }
        // `U&"\0064blink"` spells a name the checks below wouldn't recognise.
        guard !code.indices.dropLast(2).contains(where: { index in
            code[index].isWord("U") && code[index + 1].isSymbol("&") && code[index + 2].kind == .quotedIdentifier
                && code[index].range.upperBound == code[index + 1].range.lowerBound
                && code[index + 1].range.upperBound == code[index + 2].range.lowerBound
        }) else { return false }
        return !zip(code, code.dropFirst()).contains { name, next in
            next.isSymbol("(") && name.name.map(hasSideEffects) == true
        }
    }

    private static func hasSideEffects(_ function: String) -> Bool {
        let name = function.lowercased()
        return sideEffectFunctions.contains {
            $0.hasSuffix("*") ? name.hasPrefix($0.dropLast()) : name == $0
        }
    }

    public static func isReadOnly(_ sql: String, engine: DatabaseKind) -> Bool {
        (try? classify(sql, engine: engine))?.access == .readOnly
    }
}

/// The same decision for Redis, where the command name settles it.
enum RedisCommandPolicy {
    private static let reads: Set<String> = [
        "GET", "MGET", "GETRANGE", "STRLEN", "EXISTS", "TYPE", "TTL", "PTTL", "EXPIRETIME",
        "PEXPIRETIME", "KEYS", "SCAN", "DBSIZE", "RANDOMKEY", "DUMP", "LCS",
        "HGET", "HMGET", "HGETALL", "HKEYS", "HVALS", "HLEN", "HEXISTS", "HSTRLEN", "HSCAN",
        "HRANDFIELD", "LRANGE", "LLEN", "LINDEX", "LPOS",
        "SMEMBERS", "SCARD", "SISMEMBER", "SMISMEMBER", "SRANDMEMBER", "SSCAN", "SDIFF",
        "SINTER", "SUNION", "SINTERCARD",
        "ZRANGE", "ZREVRANGE", "ZRANGEBYSCORE", "ZREVRANGEBYSCORE", "ZRANGEBYLEX",
        "ZREVRANGEBYLEX", "ZCARD", "ZCOUNT", "ZLEXCOUNT", "ZSCORE", "ZMSCORE", "ZRANK",
        "ZREVRANK", "ZSCAN", "ZDIFF", "ZINTER", "ZUNION", "ZINTERCARD", "ZRANDMEMBER",
        "XRANGE", "XREVRANGE", "XLEN", "XREAD", "XINFO", "XPENDING",
        "BITCOUNT", "BITPOS", "GETBIT", "BITFIELD_RO", "SORT_RO", "PFCOUNT",
        "GEOPOS", "GEODIST", "GEOHASH", "GEOSEARCH", "GEORADIUS_RO", "GEORADIUSBYMEMBER_RO",
        "INFO", "PING", "ECHO", "TIME", "LASTSAVE", "OBJECT",
    ]

    /// Commands that only change the connection they run on.
    private static let sessionCommands: Set<String> = [
        "SELECT", "MULTI", "EXEC", "DISCARD", "WATCH", "UNWATCH", "AUTH", "HELLO", "RESET", "QUIT",
        "CLIENT",
    ]

    static func classify(_ text: String) throws -> (statement: String, access: MCPSQLPolicy.Access) {
        let lines = RedisCommandLine.scriptLines(text)
        guard let line = lines.first else { throw MCPSQLPolicy.Rejection("The command is empty.") }
        guard lines.count == 1 else {
            throw MCPSQLPolicy.Rejection("Only a single command is allowed (got \(lines.count)).")
        }
        guard let name = RedisCommandLine.tokenize(line)?.first?.uppercased() else {
            throw MCPSQLPolicy.Rejection("Unbalanced quote in the command.")
        }
        guard !sessionCommands.contains(name) else {
            throw MCPSQLPolicy.Rejection("\(name) only affects its own connection and is not supported here.")
        }
        return (line, reads.contains(name) ? .readOnly : .write)
    }
}
