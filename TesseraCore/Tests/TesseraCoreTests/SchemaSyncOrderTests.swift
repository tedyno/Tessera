import XCTest
@testable import DBKit

/// The script in the order the servers insist on. Every case here once failed on one of them.
final class SchemaSyncOrderTests: XCTestCase {
    private typealias Table = SchemaDescription.Table
    private typealias Column = SchemaDescription.Column
    private typealias Constraint = SchemaDescription.Constraint
    private typealias Index = SchemaDescription.Index

    private func compare(_ source: [Table], _ target: [Table], engine: DatabaseKind = .postgres) -> SchemaComparison {
        func describe(_ tables: [Table]) -> SchemaDescription {
            SchemaDescription(engine: engine, schemas: engine == .postgres ? ["public"] : [], tables: tables)
        }
        return SchemaComparison(source: describe(source), target: describe(target))
    }

    private func script(_ comparison: SchemaComparison, statements: [String: String] = [:]) -> SchemaSyncScript.Script {
        SchemaSyncScript.script(for: comparison, createStatements: statements, sourceName: "a", targetName: "b")
    }

    private func table(_ name: String, schema: String? = "public", _ columns: [Column] = [.init(name: "id", type: "integer", isNullable: false)],
                       indexes: [Index] = [], constraints: [Constraint] = []) -> Table {
        Table(name: .init(schema: schema, name: name), columns: columns, indexes: indexes, constraints: constraints)
    }

    private func key(_ name: String?, _ columns: String = "id") -> Constraint {
        .init(kind: .primaryKey, name: name, definition: "PRIMARY KEY (\(columns))")
    }

    private func reference(_ name: String, _ table: String) -> Constraint {
        .init(kind: .foreignKey, name: name, definition: "FOREIGN KEY (ref) REFERENCES \(table)(id)")
    }

    private func position(_ text: String, in script: String, file: StaticString = #filePath, line: UInt = #line) throws -> String.Index {
        try XCTUnwrap(script.range(of: text), "\(text) is missing in\n\(script)", file: file, line: line).lowerBound
    }

    func testRemovalsRunInTheOrderTheyAreWritten() {
        let parent = table("a_parent", constraints: [key("parent_key")])
        let child = table("child", constraints: [reference("to_parent", "a_parent")])
        var view = Table(name: .init(schema: "public", name: "z_view"), kind: .view)
        view.query = "SELECT id FROM a_parent"
        let script = script(compare([], [parent, child, view]))
        XCTAssertEqual(script.removals.map(\.sql), [
            "DROP VIEW \"public\".\"z_view\";", "DROP TABLE \"public\".\"child\";", "DROP TABLE \"public\".\"a_parent\";",
        ])
    }

    func testTablesPointingAtEachOtherLoseAKeyFirst() {
        let script = script(compare([], [table("a", constraints: [reference("a_b", "b")]), table("b", constraints: [reference("b_a", "a")])]))
        XCTAssertEqual(script.removals.map(\.sql), [
            "ALTER TABLE \"public\".\"a\" DROP CONSTRAINT \"a_b\";", "DROP TABLE \"public\".\"b\";", "DROP TABLE \"public\".\"a\";",
        ])
    }

    func testForeignKeyStepsAsideForTheKeyItPointsTo() throws {
        let child = table("child", constraints: [reference("to_parent", "parent")])
        let text = script(compare([table("parent", constraints: [key("new", "id, at")]), child],
                                  [table("parent", constraints: [key("old")]), child])).text
        // The source has no key on `id` alone, so this one can't come back.
        XCTAssertTrue(text.contains("-- Fails while \"public\".\"child\" has the foreign key \"to_parent\".\n"), text)

        let unique = Index(name: "by_id", qualifier: "UNIQUE", body: "USING btree (id)")
        let fine = script(compare([table("parent", indexes: [unique], constraints: [key("new", "id, at")]), child],
                                  [table("parent", constraints: [key("old")]), child])).text
        let drop = try position("DROP CONSTRAINT \"to_parent\"", in: fine)
        XCTAssertLessThan(drop, try position("DROP CONSTRAINT \"old\"", in: fine))
        XCTAssertLessThan(try position("CREATE UNIQUE INDEX \"by_id\"", in: fine), try position("ADD CONSTRAINT \"to_parent\"", in: fine))
        XCTAssertFalse(fine.contains("-- Fails while"), fine)
    }

    func testMySQLReleasesForeignKeyOfRetypedColumns() throws {
        func side(_ type: String) -> [Table] {
            let link = Constraint(kind: .foreignKey, name: "link", definition: "FOREIGN KEY (`ref`) REFERENCES `parent` (`id`)")
            return [table("parent", schema: nil, [.init(name: "id", type: type, isNullable: false)], constraints: [key(nil, "`id`")]),
                    table("child", schema: nil, [.init(name: "ref", type: type)], constraints: [link])]
        }
        let statements = ["parent": "CREATE TABLE `parent` (\n  `id` bigint NOT NULL,\n  PRIMARY KEY (`id`)\n)",
                          "child": "CREATE TABLE `child` (\n  `ref` bigint DEFAULT NULL\n)"]
        let comparison = compare(side("bigint"), side("int"), engine: .mysql)
        let text = script(comparison, statements: statements).text
        let drop = try position("DROP FOREIGN KEY `link`", in: text), add = try position("ADD CONSTRAINT `link`", in: text)
        XCTAssertLessThan(drop, try position("MODIFY COLUMN `id`", in: text))
        XCTAssertLessThan(try position("MODIFY COLUMN `ref`", in: text), add)

        // With only one end chosen the two no longer fit, and the script says so.
        let half = SchemaSyncScript.text(for: comparison, objects: [comparison.objects.first { $0.name.name == "parent" }!.id],
                                         createStatements: statements, sourceName: "a", targetName: "b")
        XCTAssertTrue(half.contains("-- Fails while `child` has the foreign key `link`."), half)
        XCTAssertFalse(half.contains("DROP FOREIGN KEY"), half)
    }

    func testNullabilityWaitsForThePrimaryKeyToGo() {
        let comparison = compare([table("t", [.init(name: "id", type: "integer")])], [table("t", constraints: [key("t_pkey")])])
        XCTAssertFalse(script(comparison).text.contains("DROP NOT NULL"))
        let object = comparison.objects[0]
        let effects = SchemaSyncScript.effects(on: object, in: comparison)
        XCTAssertEqual(object.items.first { $0.kind == .column }.map { effects[$0.id]?.outcome }, .byHand)
    }

    func testNamesThatChangedHands() {
        func indexes(_ names: String...) -> [Index] {
            zip(names, ["a", "b", "c"]).filter { $0.0 != "-" }.map { .init(name: $0, body: "USING btree (\($1))") }
        }
        // `x` is still taken when `w` is to get it.
        let chain = script(compare([table("t", indexes: indexes("x", "y", "z"))], [table("t", indexes: indexes("w", "x", "y"))])).text
        XCTAssertFalse(chain.contains("RENAME TO \"x\""), chain)
        XCTAssertTrue(chain.contains("DROP INDEX \"public\".\"w\";"), chain)
        // `x` is another index over there, which would otherwise stay and keep its name.
        let taken = compare([table("t", indexes: indexes("x"))], [table("t", indexes: indexes("w", "x"))])
        XCTAssertEqual(taken.objects[0].items.map { "\($0.name) \($0.change)" }.sorted(), ["w onlyInTarget", "x different"])
        XCTAssertEqual(taken.reversed().objects[0].items.map { "\($0.name) \($0.change)" }.sorted(), ["w onlyInSource", "x different"])
    }

    func testRenamedTableWarnsOfItsOldIndexNames() {
        let index = Index(name: "by_mail", body: "USING btree (id)")
        let text = script(compare([table("customers", indexes: [index])], [table("users", indexes: [index])])).text
        XCTAssertTrue(text.contains("-- Fails while \"public\".\"users\" has something named \"by_mail\".\nCREATE INDEX \"by_mail\""), text)
    }

    // MARK: SQLite

    private func sqlite(_ name: String, _ sql: String, _ columns: [Column], indexes: [Index] = [], constraints: [Constraint] = []) -> Table {
        Table(name: .init(name: name), columns: columns, indexes: indexes, constraints: constraints, createSQL: sql)
    }

    func testSQLiteLeavesOutWhatNeedsAMissingColumn() {
        let id = Column(name: "id", type: "int"), needed = Column(name: "needed", type: "int", isNullable: false)
        let source = sqlite("t", "CREATE TABLE t (id int, needed int NOT NULL)", [id, needed],
                            indexes: [.init(name: "i", body: "(\"needed\")")])
        var view = Table(name: .init(name: "v"), kind: .view)
        view.query = "SELECT \"needed\" FROM t"
        view.createSQL = "CREATE VIEW v AS SELECT \"needed\" FROM t"
        let comparison = compare([source, view], [sqlite("t", "CREATE TABLE t (id int)", [id])], engine: .sqlite)
        let script = script(comparison)
        // SQLite would take the name for a string.
        XCTAssertEqual(script.statementCount, 0, script.text)
        XCTAssertTrue(script.hasManualSteps)
        XCTAssertTrue(SchemaSyncScript.isCreatedByHand(comparison.objects.first { $0.kind == .view }!, in: comparison))
    }

    func testSQLiteOffersOnlyTheDropsItCanDo() {
        let columns = ["id", "single", "tied", "free"].map { Column(name: $0, type: "int") }
        let target = sqlite("t", "CREATE TABLE t (id int, single int UNIQUE, tied int, free int CHECK (free > 0), CHECK (tied > id))", columns,
                            constraints: [.init(kind: .unique, definition: "UNIQUE (\"single\")"),
                                          .init(kind: .check, definition: "CHECK (free > 0)"), .init(kind: .check, definition: "CHECK (tied > id)")])
        let script = script(compare([sqlite("t", "CREATE TABLE t (id int)", [columns[0]])], [target], engine: .sqlite))
        XCTAssertEqual(script.removals.map(\.sql), ["ALTER TABLE \"t\" DROP COLUMN \"free\";"])
    }

    func testSQLiteForeignKeyComesWithItsColumn() {
        let id = Column(name: "id", type: "int"), ref = Column(name: "ref", type: "int")
        let source = sqlite("t", "CREATE TABLE t (id int, ref int REFERENCES p (id))", [id, ref],
                            constraints: [.init(kind: .foreignKey, definition: "FOREIGN KEY (\"ref\") REFERENCES \"p\" (\"id\")")])
        let comparison = compare([source], [sqlite("t", "CREATE TABLE t (id int)", [id])], engine: .sqlite)
        XCTAssertFalse(script(comparison).hasManualSteps)
        XCTAssertTrue(SchemaSyncScript.effects(on: comparison.objects[0], in: comparison).values.allSatisfy { $0.outcome == .runs })
    }

    // MARK: Same meaning, other words

    func testWordingThatChangesOnTheWayThroughTheServer() {
        func same(_ left: String, _ right: String, _ engine: DatabaseKind) -> Bool { SQLCanonicalText.isSame(left, right, engine: engine) }
        XCTAssertTrue(same("((s)::text = ANY ((ARRAY['a'::character varying, 'b,]'::character varying])::text[]))",
                           "((s)::text = ANY (ARRAY[('a'::character varying)::text, ('b,]'::character varying)::text]))", .postgres))
        XCTAssertFalse(same("((s)::text = ANY ((ARRAY['a'::character varying])::text[]))",
                            "((s)::text = ANY (ARRAY[('b'::character varying)::text]))", .postgres))
        XCTAssertFalse(same("(\"A\" = ANY (ARRAY[1]))", "(\"a\" = ANY (ARRAY[1]))", .postgres))
        XCTAssertTrue(same("(`n` > -(9))", "(`n` > -9)", .mysql))
        XCTAssertTrue(same("(`s` like _utf8mb4'x')", "(`s` like 'x')", .mysql))
        XCTAssertFalse(same("(`s` = '-(9)')", "(`s` = '-9')", .mysql))
        XCTAssertFalse(same("(`n` - (`a`))", "(`n` - `a` - 1)", .mysql))
    }

    func testExpressionsAsMySQLKeepsThem() {
        func read(_ text: String) -> String { MySQLSchemaReader.catalogExpression(text) }
        XCTAssertEqual(read("(`s` <> _utf8mb4\\'it\\'\\'s\\')"), "(`s` <> _utf8mb4'it''s')")
        XCTAssertEqual(read("(`s` like 'a\\\\_b')"), "(`s` like 'a\\\\_b')")
        let twice = String(decoding: "kůň".utf8.map { UInt16($0) }, as: UTF16.self)
        XCTAssertEqual(read("(`s` <> '\(twice)')"), "(`s` <> 'kůň')")
        XCTAssertEqual(read("(`s` <> 'é')"), "(`s` <> 'é')")
    }
}
