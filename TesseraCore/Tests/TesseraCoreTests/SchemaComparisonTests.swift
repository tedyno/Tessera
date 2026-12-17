import XCTest
@testable import DBKit

final class SchemaComparisonTests: XCTestCase {
    private typealias Table = SchemaDescription.Table
    private typealias Column = SchemaDescription.Column

    private func compare(_ source: [Table], _ target: [Table], engine: DatabaseKind = .postgres,
                         ignoringNames: Bool = false) -> SchemaComparison {
        func describe(_ tables: [Table]) -> SchemaDescription {
            SchemaDescription(engine: engine, schemas: engine == .postgres ? ["public"] : [], tables: tables)
        }
        return SchemaComparison(source: describe(source), target: describe(target), ignoringNames: ignoringNames)
    }

    private func table(_ name: String, schema: String? = "public", _ columns: [Column] = [.init(name: "id", type: "integer")],
                       indexes: [SchemaDescription.Index] = [], constraints: [SchemaDescription.Constraint] = []) -> Table {
        Table(name: .init(schema: schema, name: name), columns: columns, indexes: indexes, constraints: constraints)
    }

    private func script(_ comparison: SchemaComparison, objects: Set<String>? = nil) -> String {
        SchemaSyncScript.text(for: comparison, objects: objects, sourceName: "dev", targetName: "prod")
    }

    // MARK: Comparing

    func testSidesAndOrder() {
        let comparison = compare([table("b"), table("a"), table("same")],
                                 [table("same"), table("c"), table("a", [.init(name: "id", type: "bigint")])])
        XCTAssertEqual(comparison.objects.map(\.name.name), ["a", "b", "c"])
        XCTAssertEqual(comparison.objects.map(\.change), [.different, .onlyInSource, .onlyInTarget])
        XCTAssertEqual(comparison.objects[0].items, [
            .init(kind: .column, name: "id", change: .different, source: "integer", target: "bigint", facets: [.type]),
        ])
        XCTAssertEqual(comparison.identicalCount, 1)
    }

    func testSameNameInAnotherSchemaIsAnotherTable() {
        let comparison = compare([table("a", schema: "public")], [table("a", schema: "sales")])
        XCTAssertEqual(comparison.objects.map(\.change), [.onlyInSource, .onlyInTarget])
        XCTAssertEqual(Set(comparison.objects.map(\.id)).count, 2)
    }

    func testPostgresNamesAreCaseSensitiveAndOthersAreNot() {
        XCTAssertEqual(compare([table("Orders")], [table("orders")]).objects.count, 2)
        XCTAssertEqual(compare([table("Orders", schema: nil)], [table("orders", schema: nil)], engine: .mysql).objects.count, 0)
        // Where both exist, each has its own counterpart.
        let both = compare([table("Orders", schema: nil), table("orders", schema: nil, [.init(name: "x", type: "int")])],
                           [table("orders", schema: nil, [.init(name: "x", type: "int")]), table("Orders", schema: nil)], engine: .mysql)
        XCTAssertEqual(both.objects.count, 0)
    }

    /// MySQL numbers its constraint names in the order they were made.
    func testConstraintsPairByDefinitionBeforeName() {
        let a = "FOREIGN KEY (`a`) REFERENCES `x` (`id`)", b = "FOREIGN KEY (`b`) REFERENCES `x` (`id`)"
        let source = table("t", schema: nil, constraints: [.init(kind: .foreignKey, name: "t_ibfk_1", definition: a),
                                                           .init(kind: .foreignKey, name: "t_ibfk_2", definition: b)])
        let target = table("t", schema: nil, constraints: [.init(kind: .foreignKey, name: "t_ibfk_1", definition: b),
                                                           .init(kind: .foreignKey, name: "t_ibfk_2", definition: a)])
        let items = compare([source], [target], engine: .mysql).objects.flatMap(\.items)
        XCTAssertEqual(items.map(\.isRenamed), [true, true])
        XCTAssertEqual(compare([source], [target], engine: .mysql, ignoringNames: true).objects.count, 0)
    }

    func testChangedConstraintIsOneDifference() {
        let source = table("t", constraints: [.init(kind: .check, name: "ok", definition: "CHECK ((a > 0))")])
        let target = table("t", constraints: [.init(kind: .check, name: "ok", definition: "CHECK ((a > 1))")])
        let items = compare([source], [target], ignoringNames: true).objects.flatMap(\.items)
        XCTAssertEqual(items, [.init(kind: .check, name: "ok", change: .different, source: "CHECK ((a > 0))", target: "CHECK ((a > 1))")])
    }

    func testColumnGoesByTheCollationOfItsTable() {
        func t(_ own: String?, _ shared: String) -> Table {
            Table(name: .init(name: "t"), columns: [.init(name: "a", type: "text", collation: own)], options: [.init(.collation, shared)])
        }
        XCTAssertEqual(compare([t(nil, "x")], [t("x", "y")], engine: .mysql).objects[0].items.map(\.kind), [.collation])
        XCTAssertEqual(compare([t(nil, "x")], [t("y", "x")], engine: .mysql).objects[0].items.map(\.facets), [[.collation]])
    }

    func testEnginesThatCanBeCompared() {
        XCTAssertTrue(DatabaseKind.mysql.isComparable(with: .mariadb))
        XCTAssertTrue(DatabaseKind.postgres.isComparable(with: .postgres))
        XCTAssertFalse(DatabaseKind.postgres.isComparable(with: .mysql))
        XCTAssertFalse(DatabaseKind.redis.isComparable(with: .redis))
    }

    func testWordingDependsOnTheServer() {
        func differ(_ a: String, _ b: String, _ engine: DatabaseKind = .postgres) -> Bool {
            SchemaComparison(source: .init(engine: engine, serverVersion: a), target: .init(engine: engine, serverVersion: b)).wordingMayDiffer
        }
        XCTAssertFalse(differ("18.1 (Debian)", "18.3"))
        XCTAssertTrue(differ("14.9", "18.1"))
        XCTAssertTrue(differ("10.4.12-MariaDB", "10.1.1", .mysql))
        XCTAssertFalse(differ("3.43", "4.0", .sqlite))
    }

    func testOutlineOfAnObjectOneSideHas() {
        let only = compare([table("t", [.init(name: "id", type: "integer", isNullable: false, supply: .identity(always: true))],
                                  indexes: [.init(name: "i", qualifier: "UNIQUE", body: "USING btree (id)")])], [])
        XCTAssertEqual(only.objects[0].outline, ["id integer GENERATED ALWAYS AS IDENTITY NOT NULL", "i: UNIQUE USING btree (id)"])
    }

    func testItemsWithoutNamesHaveDistinctIDs() {
        let checks: [SchemaDescription.Constraint] = [.init(kind: .check, definition: "CHECK (a)"), .init(kind: .check, definition: "CHECK (b)")]
        let items = compare([table("t", schema: nil, constraints: checks)], [table("t", schema: nil)], engine: .sqlite).objects[0].items
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
    }

    // MARK: Reading MySQL's words

    func testIntegerWidthMeansNothing() {
        for (from, to) in [("int(11)", "int"), ("int(10) unsigned", "int unsigned"), ("tinyint(4)", "tinyint"), ("tinyint(1)", "tinyint(1)"),
                           ("year(4)", "year"), ("int(5) unsigned zerofill", "int(5) unsigned zerofill"), ("varchar(20)", "varchar(20)"),
                           ("decimal(10,2)", "decimal(10,2)")] {
            XCTAssertEqual(MySQLSchemaReader.canonicalType(from), to)
        }
    }

    func testOuterParentheses() {
        for (from, to) in [("(a * 2)", "a * 2"), ("((a))", "a"), ("(a) + (b)", "(a) + (b)"), ("a", "a"), ("concat(')', a)", "concat(')', a)")] {
            XCTAssertEqual(MySQLSchemaReader.withoutOuterParentheses(from), to)
        }
    }

    func testDefaultsOfBothServersReadAlike() {
        func mysql(_ value: String?, _ type: String = "varchar(9)", expression: Bool = false) -> String? {
            MySQLSchemaReader.canonicalDefault(value, type: type, isExpression: expression, isMariaDB: false)
        }
        func mariadb(_ value: String?, _ type: String = "varchar(9)") -> String? {
            MySQLSchemaReader.canonicalDefault(value, type: type, isExpression: false, isMariaDB: true)
        }
        XCTAssertEqual(mysql("new"), mariadb("'new'"))
        XCTAssertEqual(mysql("0", "int"), mariadb("0", "int"))
        XCTAssertEqual(mysql("a'b"), mariadb("'a''b'"))
        XCTAssertEqual(mysql("CURRENT_TIMESTAMP", "timestamp"), mariadb("current_timestamp()", "timestamp"))
        XCTAssertEqual(mysql("CURRENT_TIMESTAMP(6)", "timestamp(6)", expression: true), mariadb("current_timestamp(6)", "timestamp(6)"))
        XCTAssertEqual(mysql("uuid()", expression: true), mariadb("uuid()"))
        XCTAssertNil(mysql(nil))
        XCTAssertNil(mariadb("NULL"))
        // The word and the missing value are not the same default.
        XCTAssertEqual(mysql("NULL"), "'NULL'")
        XCTAssertEqual(mariadb("'NULL'"), "'NULL'")
    }

    // MARK: Reading CREATE TABLE

    func testCreateTableParts() throws {
        let text = try XCTUnwrap(CreateTableText("""
            CREATE TABLE "a (b" ( -- note, with a comma
              'id' INTEGER PRIMARY KEY, [check] TEXT COLLATE nocase DEFAULT ('x,y') CHECK ([check] <> ')'),
              total AS (id * (1 + 2)) STORED, "constraint" INT,
              CONSTRAINT c CHECK (id > 0), FOREIGN KEY (id) REFERENCES b (c)) STRICT, WITHOUT ROWID
            """, syntax: .sqlite))
        XCTAssertEqual(text.items.map(\.column), ["id", "check", "total", "constraint", nil, nil])
        XCTAssertEqual(text.checks, ["[check] <> ')'", "id > 0"])
        XCTAssertEqual(text.generatedExpression(ofColumn: "TOTAL"), "id * (1 + 2)")
        XCTAssertEqual(text.collation(ofColumn: "check"), "NOCASE")
        XCTAssertNil(text.collation(ofColumn: "id"))
        XCTAssertEqual(text.options, "STRICT, WITHOUT ROWID")
        for broken in ["", "CREATE TABLE t", "CREATE TABLE t (a, (", "CREATE TABLE t ("] {
            XCTAssertNil(CreateTableText(broken, syntax: .sqlite), broken)
        }
    }

    // MARK: Script

    func testNothingThatLosesDataIsLeftToRun() {
        let comparison = compare(
            [table("kept", [.init(name: "id", type: "integer")])],
            [table("kept", [.init(name: "id", type: "integer"), .init(name: "extra", type: "text")],
                   indexes: [.init(name: "i", body: "USING btree (id)")], constraints: [.init(kind: .unique, name: "u", definition: "UNIQUE (id)")]),
             table("gone\nDROP TABLE x")])
        let text = script(comparison)
        for word in ["DROP TABLE", "DROP COLUMN \"extra\"", "DROP INDEX", "DROP CONSTRAINT"] { XCTAssertTrue(text.contains(word), word) }
        XCTAssertEqual(SQLScript.statements(in: text, syntax: .postgres), [], text)
    }

    /// Neither a name in the heading nor one in a comment can break out of it.
    func testHeadingStaysOneLine() {
        let text = SchemaSyncScript.text(for: compare([], []), sourceName: "a\nDROP TABLE x;", targetName: "b\r\nc")
        XCTAssertEqual(SQLScript.statements(in: text, syntax: .postgres), [], text)
    }

    func testOnlyChosenObjects() {
        let comparison = compare([table("a"), table("b")], [])
        let text = script(comparison, objects: [comparison.objects[1].id])
        XCTAssertFalse(text.contains("\"a\""))
        XCTAssertTrue(text.contains("CREATE TABLE \"public\".\"b\""))
    }

    func testReversedScriptChangesTheOtherSide() {
        let old = table("t"), new = table("t", [.init(name: "id", type: "integer"), .init(name: "extra", type: "text")])
        let comparison = compare([old, table("a")], [new, table("b")])
        XCTAssertEqual(SQLScript.statements(in: script(comparison, objects: [comparison.objects[2].id]), syntax: .postgres), [])

        let reversed = comparison.reversed()
        XCTAssertEqual(reversed, compare([new, table("b")], [old, table("a")]))
        let text = script(reversed)
        XCTAssertTrue(text.contains("ADD COLUMN \"extra\""), text)
        XCTAssertTrue(text.contains("CREATE TABLE \"public\".\"b\""), text)
        XCTAssertTrue(text.contains("-- DROP TABLE \"public\".\"a\""), text)
    }

    /// The sides may spell a name differently, and an object is picked by its id.
    func testReversingKeepsTheIDs() {
        let comparison = compare([table("Orders", schema: nil)],
                                 [table("orders", schema: nil, [.init(name: "id", type: "bigint")])], engine: .mysql)
        XCTAssertEqual(comparison.objects.count, 1)
        XCTAssertEqual(comparison.reversed().objects.map(\.id), comparison.objects.map(\.id))
        XCTAssertEqual(SchemaSyncScript.tablesToPrint(for: comparison.reversed(), objects: [comparison.objects[0].id]), ["orders"])
    }

    func testEnumValuesAreAddedInPlaceBeforeTheTransaction() {
        func describe(_ labels: [String]) -> SchemaDescription {
            SchemaDescription(engine: .postgres, schemas: ["public"], enums: [.init(name: .init(schema: "public", name: "mood"), labels: labels)])
        }
        let added = script(SchemaComparison(source: describe(["a", "b", "c", "d"]), target: describe(["b", "d"])))
        XCTAssertTrue(added.hasSuffix("""


            ALTER TYPE "public"."mood" ADD VALUE 'a' BEFORE 'b';

            ALTER TYPE "public"."mood" ADD VALUE 'c' AFTER 'b';

            """), added)
        for other in [["a", "x"], ["d", "a"]] {
            let text = script(SchemaComparison(source: describe(["a", "d"]), target: describe(other)))
            XCTAssertEqual(SQLScript.statements(in: text, syntax: .postgres), [], text)
            XCTAssertTrue(text.contains("by hand"))
        }
    }

    func testViewsFollowTheViewsTheyRead() {
        func view(_ name: String, _ query: String) -> Table { Table(name: .init(name: name), kind: .view, query: query) }
        let text = script(compare([view("a", "select * from `b`"), view("b", "select * from c"), view("c", "select 1 AS a")], [], engine: .mysql))
        let order = SQLScript.statements(in: text, syntax: .mysql).map { $0.contains("VIEW `a`") ? "a" : $0.contains("VIEW `b`") ? "b" : "c" }
        // `c` only looks like it reads `a`; the circle is broken without losing anyone.
        XCTAssertEqual(order.count, 3)
        XCTAssertEqual(Set(order), ["a", "b", "c"])
        let straight = script(compare([view("a", "select * from b"), view("b", "select * from c"), view("c", "select 1")], [], engine: .mysql))
        XCTAssertEqual(SQLScript.statements(in: straight, syntax: .mysql).map { String($0.split(separator: "`")[1]) }, ["c", "b", "a"])
    }

    func testForeignKeysLeaveTheCreateStatement() {
        let created = """
            CREATE TABLE `t` (
              `id` int NOT NULL AUTO_INCREMENT,
              `note` text COMMENT ') AUTO_INCREMENT=9, CONSTRAINT `x` FOREIGN',
              PRIMARY KEY (`id`),
              CONSTRAINT `fk` FOREIGN KEY (`id`) REFERENCES `u` (`id`),
              CONSTRAINT `fk2` FOREIGN KEY (`id`) REFERENCES `v` (`id`)
            ) ENGINE=InnoDB AUTO_INCREMENT=42 DEFAULT CHARSET=utf8mb4
            """
        XCTAssertEqual(SchemaSyncScript.withoutForeignKeys(created), """
            CREATE TABLE `t` (
              `id` int NOT NULL AUTO_INCREMENT,
              `note` text COMMENT ') AUTO_INCREMENT=9, CONSTRAINT `x` FOREIGN',
              PRIMARY KEY (`id`)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
            """)
    }

    func testThousandsOfTablesCompareFast() {
        let tables = (0..<4000).map { index in
            table("t\(index)", (0..<20).map { .init(name: "c\($0)", type: $0 == 3 && index % 2 == 0 ? "text" : "integer") })
        }
        let other = (0..<4000).map { index in table("t\(index)", (0..<20).map { .init(name: "c\($0)", type: "integer") }) }
        let clock = ContinuousClock()
        var comparison: SchemaComparison?
        let elapsed = clock.measure { comparison = compare(tables, other) }
        XCTAssertEqual(comparison?.objects.count, 2000)
        XCTAssertLessThan(elapsed, .seconds(5))
    }
}
