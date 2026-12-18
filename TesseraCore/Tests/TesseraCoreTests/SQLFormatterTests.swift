import XCTest
@testable import DBKit

final class SQLFormatterTests: XCTestCase {

    private func pg(_ sql: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let result = SQLFormatter.format(sql, syntax: .postgres) else {
            XCTFail("refused to format", file: file, line: line)
            return sql
        }
        return result
    }

    private func mysql(_ sql: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        guard let result = SQLFormatter.format(sql, syntax: .mysql) else {
            XCTFail("refused to format", file: file, line: line)
            return sql
        }
        return result
    }

    // MARK: Layout

    func testClausesGetTheirOwnLinesAndIndentedContents() {
        XCTAssertEqual(pg("select a, b from t where a = 1 and b = 2 order by a desc limit 10"), """
            SELECT
              a,
              b
            FROM
              t
            WHERE
              a = 1
              AND b = 2
            ORDER BY
              a DESC
            LIMIT 10
            """)
    }

    func testJoinsStartLinesAndTheirConditionsIndentFurther() {
        XCTAssertEqual(pg("select * from a left outer join b on b.id = a.b_id and b.x = 1 join c using (id)"), """
            SELECT
              *
            FROM
              a
              LEFT OUTER JOIN b ON b.id = a.b_id
                AND b.x = 1
              JOIN c USING (id)
            """)
    }

    func testSubqueryIsNested() {
        XCTAssertEqual(pg("select a from t where a in (select b from u where c = 1)"), """
            SELECT
              a
            FROM
              t
            WHERE
              a IN (
                SELECT
                  b
                FROM
                  u
                WHERE
                  c = 1
              )
            """)
    }

    func testCommonTableExpressions() {
        XCTAssertEqual(pg("with x as (select 1 as n), y as (select 2) select * from x, y"), """
            WITH
              x AS (
                SELECT
                  1 AS n
              ),
              y AS (
                SELECT
                  2
              )
            SELECT
              *
            FROM
              x,
              y
            """)
    }

    func testUnionAll() {
        XCTAssertEqual(pg("select 1 union all select 2"), """
            SELECT
              1
            UNION ALL
            SELECT
              2
            """)
    }

    func testInsertValuesAndUpdate() {
        XCTAssertEqual(pg("insert into t (a, b) values (1, 'x'), (2, 'y') returning id"), """
            INSERT INTO
              t (a, b)
            VALUES
              (1, 'x'),
              (2, 'y')
            RETURNING
              id
            """)
        XCTAssertEqual(pg("update t set a = 1, b = 2 where id = 3"), """
            UPDATE
              t
            SET
              a = 1,
              b = 2
            WHERE
              id = 3
            """)
    }

    func testDeleteFromStaysOnOneLine() {
        XCTAssertEqual(pg("delete from t where id = 1"), """
            DELETE FROM
              t
            WHERE
              id = 1
            """)
    }

    func testMultipleStatementsAreSeparatedByABlankLine() {
        XCTAssertEqual(pg("select 1; select 2;"), """
            SELECT
              1;

            SELECT
              2;
            """)
    }

    func testTrailingNewlineIsKept() {
        XCTAssertEqual(pg("select 1;\n"), "SELECT\n  1;\n")
    }

    // MARK: Words that only look like clauses

    func testBetweenAndIsNotACondition() {
        XCTAssertEqual(pg("select a from t where a between 1 and 5 and b = 2"), """
            SELECT
              a
            FROM
              t
            WHERE
              a BETWEEN 1 AND 5
              AND b = 2
            """)
    }

    func testClauseWordsInsideFunctionsAndWindowsStayInline() {
        let result = pg("select extract(year from d), row_number() over (partition by a order by b) from t")
        XCTAssertTrue(result.contains("extract(year FROM d)"), result)
        XCTAssertTrue(result.contains("row_number() OVER (PARTITION BY a ORDER BY b)"), result)
    }

    func testIsDistinctFromAndForUpdate() {
        let result = pg("select a from t where a is distinct from b for update")
        XCTAssertTrue(result.contains("a IS DISTINCT FROM b FOR UPDATE"), result)
    }

    func testWithRollupIsNotACommonTableExpression() {
        let result = mysql("select a, count(*) from t group by a with rollup")
        XCTAssertTrue(result.hasSuffix("GROUP BY\n  a WITH ROLLUP"), result)
    }

    func testMySQLValuesFunctionInOnDuplicateKeyUpdate() {
        let result = mysql("insert into t (a) values (1) on duplicate key update a = values(a)")
        XCTAssertTrue(result.contains("ON DUPLICATE KEY UPDATE a = VALUES(a)"), result)
    }

    func testLeftAsAFunction() {
        let result = mysql("select left(name, 3) from t")
        XCTAssertTrue(result.contains("LEFT(name, 3)"), result)
    }

    // MARK: Spacing

    func testBinaryOperatorsGetSpaces() {
        XCTAssertTrue(pg("select a from t where a=1 and b<=2 and c<>d").contains("a = 1\n  AND b <= 2\n  AND c <> d"))
    }

    func testSignsCastsAndParametersKeepTheirSpacing() {
        let result = pg("select -1, a::int, $1, a - -1 from t where x = -2")
        XCTAssertTrue(result.contains("-1,"), result)
        XCTAssertTrue(result.contains("a::int,"), result)
        XCTAssertTrue(result.contains("$1,"), result)
        XCTAssertTrue(result.contains("a - -1"), result)
        XCTAssertTrue(result.contains("x = -2"), result)
    }

    func testFunctionCallStaysGluedToItsParenthesis() {
        // MySQL reads `count (*)` as a name, not a call.
        XCTAssertTrue(mysql("select count(*) from t").contains("count(*)"))
    }

    func testQualifiedStarAndJsonOperators() {
        let result = pg("select t.*, data->>'k' from t")
        XCTAssertTrue(result.contains("t.*,"), result)
        XCTAssertTrue(result.contains("data ->> 'k'"), result)
    }

    func testStringPrefixesStayGlued() {
        let result = pg("select E'a\\nb', x from t")
        XCTAssertTrue(result.contains("E'a\\nb'"), result)
        XCTAssertTrue(mysql("select _utf8mb4'x', X'0a'").contains("_utf8mb4'x',\n  X'0a'"))
    }

    func testAdjacentStringsKeepTheLineBreakThatJoinsThem() {
        let result = pg("select 'a'\n'b'")
        XCTAssertTrue(result.contains("'a'\n"), result)
        XCTAssertEqual(SQLTokens(result, syntax: .postgres).tokens.count, 3)
    }

    // MARK: Keywords

    func testKeywordsAreCapitalisedButNamesAreNot() {
        XCTAssertEqual(pg("select Name from Users"), "SELECT\n  Name\nFROM\n  Users")
    }

    func testKeywordsInNamePositionsKeepTheirCase() {
        // MySQL table names can be case-sensitive: `end` must not become `END`.
        let result = mysql("select t.order, x.key from end join t on t.id = end.id")
        XCTAssertTrue(result.contains("t.order"), result)
        XCTAssertTrue(result.contains("x.key"), result)
        XCTAssertTrue(result.contains("FROM\n  end"), result)
        XCTAssertTrue(result.contains("JOIN t ON t.id = end.id"), result)
    }

    func testMySQLAliasSpelledLikeAKeywordKeepsItsCase() {
        let result = mysql("select last.id from users last order by id desc nulls last")
        XCTAssertTrue(result.contains("users last"), result)
        XCTAssertTrue(pg("select 1 from users last").contains("users LAST"))
    }

    func testCaseEnd() {
        let result = pg("select case when a then 1 else 2 end from t")
        XCTAssertTrue(result.contains("CASE WHEN a THEN 1 ELSE 2 END"), result)
    }

    func testUppercasingCanBeTurnedOff() {
        let options = SQLFormatter.Options(uppercaseKeywords: false)
        XCTAssertEqual(SQLFormatter.format("select a from t", syntax: .postgres, options: options),
                       "select\n  a\nfrom\n  t")
    }

    // MARK: Comments

    func testLineCommentEndsItsLine() {
        let result = pg("select a, -- first\n b from t")
        XCTAssertTrue(result.contains("-- first\n"), result)
        XCTAssertTrue(SQLFormatter.sameTokens(SQLTokens("select a, -- first\n b from t", syntax: .postgres),
                                              SQLTokens(result, syntax: .postgres)))
    }

    func testCommentOnItsOwnLineStaysOnItsOwnLine() {
        let result = pg("-- header\nselect a from t")
        XCTAssertTrue(result.hasPrefix("-- header\nSELECT"), result)
    }

    func testBlockCommentStaysInline() {
        XCTAssertTrue(pg("select a /* why */ from t").contains("a /* why */"))
    }

    // MARK: Left alone

    func testDDLIsKeptAsWritten() {
        let ddl = "create table t (\n    id int primary key,\n    name   text\n);"
        XCTAssertEqual(pg(ddl), ddl)
    }

    func testDollarQuotedBodyIsUntouched() {
        let sql = "do $$ begin\n  perform 1;\nend $$;"
        XCTAssertEqual(pg(sql), sql)
    }

    func testDelimiterScriptKeepsRoutineAsWritten() {
        let sql = "DELIMITER //\ncreate procedure p() begin select 1; end//\nDELIMITER ;\nselect 2;"
        let result = mysql(sql)
        XCTAssertTrue(result.contains("create procedure p() begin select 1; end//"), result)
        XCTAssertTrue(result.hasSuffix("SELECT\n  2;"), result)
    }

    func testUnfinishedTextIsRefused() {
        XCTAssertNil(SQLFormatter.format("select 'abc", syntax: .postgres))
        XCTAssertNil(SQLFormatter.format("select /* x", syntax: .postgres))
        XCTAssertNil(SQLFormatter.format("   ", syntax: .postgres))
    }

    // MARK: Safety

    func testFormattingPreservesEveryToken() {
        let samples = [
            "select a,b,c from t1 inner join t2 on t1.id=t2.id where (a>1 or b<2) and c is not null group by a having count(*)>1 order by 1",
            "select * from (select x from y) sub cross join lateral f(sub.x) as g(z)",
            "insert into t select * from u on conflict (id) do update set a = excluded.a",
            "select a from t where b not in (1,2,3) and c like 'x%' escape '\\\\' offset 5",
            "select json_agg(x order by y) filter (where z) from t",
            "update t set a = a || 'x' from u where t.id = u.id returning *",
        ]
        for sql in samples {
            guard let result = SQLFormatter.format(sql, syntax: .postgres) else {
                XCTFail("refused: \(sql)"); continue
            }
            XCTAssertTrue(SQLFormatter.sameTokens(SQLTokens(sql, syntax: .postgres),
                                                  SQLTokens(result, syntax: .postgres)), result)
            // Formatting is stable: a second pass changes nothing.
            XCTAssertEqual(SQLFormatter.format(result, syntax: .postgres), result)
        }
    }

    func testMySQLSamplesPreserveEveryToken() {
        let samples = [
            "select `a`, \"str\", @v := 1, @@session.sql_mode from `t` where x = 'it\\'s' limit 5, 10",
            "select a from t where b = 1 # trailing\n and c = 2",
            "select /*!40001 SQL_NO_CACHE */ a from t",
        ]
        for sql in samples {
            guard let result = SQLFormatter.format(sql, syntax: .mysql) else {
                XCTFail("refused: \(sql)"); continue
            }
            XCTAssertTrue(SQLFormatter.sameTokens(SQLTokens(sql, syntax: .mysql),
                                                  SQLTokens(result, syntax: .mysql)), result)
        }
    }

    func testSQLiteAndMariaDBPreserveEveryToken() {
        let cases: [(SQLSyntax, String)] = [
            (.sqlite, "select [order], `key`, \"Name\" from [my table] t where t.x = ?1 and y = :name limit 3"),
            (.sqlite, "insert into t (a) values (1) on conflict(a) do nothing"),
            (.mariadb, "select /*M!100100 a, */ b from t where c = 'x\\'y' returning id"),
            (.mariadb, "delete from t where id in (select id from u) returning *"),
        ]
        for (syntax, sql) in cases {
            guard let result = SQLFormatter.format(sql, syntax: syntax) else {
                XCTFail("refused: \(sql)"); continue
            }
            XCTAssertTrue(SQLFormatter.sameTokens(SQLTokens(sql, syntax: syntax),
                                                  SQLTokens(result, syntax: syntax)), result)
            XCTAssertEqual(SQLFormatter.format(result, syntax: syntax), result)
        }
    }

    func testSQLiteNamesAndParametersStayIntact() {
        let result = SQLFormatter.format("select [order] from [my table] where x = ?1 and y = :name",
                                         syntax: .sqlite) ?? ""
        XCTAssertTrue(result.contains("[order]"), result)
        XCTAssertTrue(result.contains("[my table]"), result)
        XCTAssertTrue(result.contains("x = ?1"), result)
        XCTAssertTrue(result.contains("y = :name"), result)
    }
}
