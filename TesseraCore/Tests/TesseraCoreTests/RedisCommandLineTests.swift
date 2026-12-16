import XCTest
@testable import DBKit

final class RedisCommandLineTests: XCTestCase {

    // MARK: Tokenizing

    func testSplitsOnWhitespace() {
        XCTAssertEqual(RedisCommandLine.tokenize("GET user:1"), ["GET", "user:1"])
        XCTAssertEqual(RedisCommandLine.tokenize("  HSET  h  f  v  "), ["HSET", "h", "f", "v"])
    }

    func testDoubleQuotesGroupWithEscapes() {
        XCTAssertEqual(RedisCommandLine.tokenize(#"SET "my key" "a \"b\" c""#),
                       ["SET", "my key", "a \"b\" c"])
        XCTAssertEqual(RedisCommandLine.tokenize(#"SET k "line\nbreak\tand\\slash""#),
                       ["SET", "k", "line\nbreak\tand\\slash"])
    }

    func testSingleQuotesGroupLiterally() {
        XCTAssertEqual(RedisCommandLine.tokenize(#"SET k 'a \n literal'"#),
                       ["SET", "k", #"a \n literal"#])
    }

    func testAdjacentQuotedAndBareJoinIntoOneToken() {
        // redis-cli concatenates: ab"cd"ef is one argument.
        XCTAssertEqual(RedisCommandLine.tokenize(#"ECHO ab"cd"ef"#), ["ECHO", "abcdef"])
    }

    func testUnbalancedQuoteIsNil() {
        XCTAssertNil(RedisCommandLine.tokenize(#"SET k "unclosed"#))
        XCTAssertNil(RedisCommandLine.tokenize("SET k 'unclosed"))
        XCTAssertNil(RedisCommandLine.tokenize(#"SET k "trailing\"#))
    }

    func testEmptyLine() {
        XCTAssertEqual(RedisCommandLine.tokenize(""), [])
        XCTAssertEqual(RedisCommandLine.tokenize("   "), [])
    }

    // MARK: Key quoting

    func testQuoteKeyOnlyWhenNeeded() {
        XCTAssertEqual(RedisCommandLine.quoteKey("user:1"), "user:1")
        XCTAssertEqual(RedisCommandLine.quoteKey("my key"), "\"my key\"")
        XCTAssertEqual(RedisCommandLine.quoteKey("a\"b"), "\"a\\\"b\"")
        XCTAssertEqual(RedisCommandLine.quoteKey(""), "\"\"")
    }

    func testQuotedKeyRoundTripsThroughTokenizer() {
        for key in ["plain", "with space", "wei\"rd", "tab\there"] {
            let line = "GET \(RedisCommandLine.quoteKey(key))"
            XCTAssertEqual(RedisCommandLine.tokenize(line), ["GET", key], key)
        }
    }

    /// The console runs line by line, so a raw line break in a key would start a command.
    func testAKeyCannotSmuggleInACommand() {
        for key in ["x\nFLUSHALL\n", "x\r\nFLUSHALL", "x\u{2028}FLUSHALL", "x\u{85}FLUSHALL", "nul\u{0}"] {
            let name = RedisCommandLine.keyName(Array(key.utf8))
            let command = RedisCommandLine.readCommand(key: name, type: "string")
            XCTAssertEqual(RedisCommandLine.scriptLines(command).count, 1, command)
            XCTAssertEqual(RedisCommandLine.tokenizeBytes(command)?.last, Array(key.utf8))
            XCTAssertEqual(RedisCommandLine.tokenize("GET \(RedisCommandLine.quoteKey(key))"), ["GET", key])
        }
    }

    func testEveryKeyNameLeadsBackToItsBytes() {
        let keys: [[UInt8]] = [[], [0xAC, 0xED, 0x00, 0x05, 0x74], [0xFF], Array("plain".utf8), Array(#""quoted""#.utf8),
                               Array(#"a\b"c"#.utf8), Array(#""\xac""#.utf8), Array("háček \u{1F600}".utf8),
                               [0x68, 0xC3], Array("\"\u{301}".utf8)]
        var names = Set<String>()
        for key in keys {
            let name = RedisCommandLine.keyName(key)
            XCTAssertEqual(RedisCommandLine.keyBytes(name), key, name)
            XCTAssertTrue(names.insert(name).inserted)
            let command = RedisCommandLine.readCommand(key: name, type: "string")
            XCTAssertEqual(RedisCommandLine.tokenizeBytes(command), [Array("GET".utf8), key], command)
        }
        XCTAssertEqual(RedisCommandLine.keyName(keys[1]), #""\xac\xed\x00\x05t""#)
        XCTAssertEqual(RedisCommandLine.keyName(keys[3]), "plain")
    }

    func testHexAndSingleQuoteEscapes() {
        XCTAssertEqual(RedisCommandLine.tokenizeBytes(#"SET "\xff\x0A" 'it\'s'"#),
                       [Array("SET".utf8), [0xFF, 0x0A], Array("it's".utf8)])
        XCTAssertEqual(RedisCommandLine.tokenize(#"ECHO "\xzz""#), ["ECHO", "xzz"])
    }

    func testNextPageLeavesOutListedKeys() {
        let listed = [[Cell("a"), Cell("string")], [Cell("b"), Cell("string")]]
        let next = [[Cell("b"), Cell("string")], [Cell("c"), Cell("string")], [Cell("c"), Cell("string")]]
        XCTAssertEqual(RedisGridDisplay.newRows(next, after: listed), [[Cell("c"), Cell("string")]])
    }

    // MARK: Read commands

    func testReadCommandPerType() {
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "string"), "GET k")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "hash"), "HGETALL k")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "list", limit: 100),
                       "LRANGE k 0 99")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "set"), "SMEMBERS k")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "zset", limit: 100),
                       "ZRANGE k 0 99 WITHSCORES")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "k", type: "stream", limit: 100),
                       "XRANGE k - + COUNT 100")
        XCTAssertEqual(RedisCommandLine.readCommand(key: "my key", type: "string"),
                       "GET \"my key\"")
    }

    // MARK: Key list rendering

    func testKeyListResultShape() {
        let result = RedisGridDisplay.keyListResult([
            RedisKeyInfo(key: "user:1", type: "hash", ttlSeconds: 60, size: 3),
            RedisKeyInfo(key: "cache:x", type: "string", ttlSeconds: nil,
                         size: 5, preview: "hello"),
        ], truncated: true)
        XCTAssertEqual(result.columns.map(\.name), ["key", "type", "ttl", "size", "value"])
        XCTAssertEqual(result.rows, [
            [Cell("user:1"), Cell("hash"), Cell("60"), Cell("3"), Cell(nil)],
            [Cell("cache:x"), Cell("string"), Cell(nil), Cell("5"), Cell("hello")],
        ])
        XCTAssertTrue(result.isTruncated)
        XCTAssertTrue(result.returnsRows)
    }
}
