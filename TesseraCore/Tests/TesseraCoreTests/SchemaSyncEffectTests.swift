import XCTest
@testable import DBKit

/// What the screen says about a script has to be what the script does.
final class SchemaSyncEffectTests: XCTestCase {
    private typealias Table = SchemaDescription.Table
    private typealias Column = SchemaDescription.Column
    private typealias Effect = SchemaSyncScript.Effect

    private func compare(_ source: [Table], _ target: [Table], engine: DatabaseKind = .postgres) -> SchemaComparison {
        func describe(_ tables: [Table]) -> SchemaDescription {
            SchemaDescription(engine: engine, schemas: engine == .postgres ? ["public"] : [], tables: tables)
        }
        return SchemaComparison(source: describe(source), target: describe(target))
    }

    private func table(_ name: String, engine: DatabaseKind = .postgres, _ columns: [Column] = [.init(name: "id", type: "integer")],
                       indexes: [SchemaDescription.Index] = [], constraints: [SchemaDescription.Constraint] = [],
                       createSQL: String? = nil) -> Table {
        Table(name: .init(schema: engine == .postgres ? "public" : nil, name: name), columns: columns, indexes: indexes,
              constraints: constraints, createSQL: createSQL)
    }

    private func effects(_ comparison: SchemaComparison, statements: [String: String] = [:]) -> [String: Effect] {
        let object = comparison.objects[0]
        let byID = SchemaSyncScript.effects(on: object, in: comparison, createStatements: statements)
        return Dictionary(uniqueKeysWithValues: object.items.map { ($0.name, byID[$0.id]!) })
    }

    private func runs(_ summary: String) -> Effect { Effect(summary: summary, outcome: .runs) }

    func testPostgres() {
        let source = table("t", [.init(name: "a", type: "text"), .init(name: "b", type: "varchar(80)", defaultValue: "'x'"),
                                 .init(name: "new", type: "text")],
                           indexes: [.init(name: "i_new", body: "USING btree (a)"), .init(name: "i", body: "USING btree (b)"),
                                     .init(name: "renamed", body: "USING hash (a)")],
                           constraints: [.init(kind: .check, name: "c_new", definition: "CHECK ((a <> ''))")])
        let target = table("t", [.init(name: "a", type: "text", isNullable: false), .init(name: "b", type: "varchar(120)"),
                                 .init(name: "old", type: "text")],
                           indexes: [.init(name: "i_old", body: "USING btree (old)"), .init(name: "i", body: "USING btree (a, b)"),
                                     .init(name: "before", body: "USING hash (a)")],
                           constraints: [.init(kind: .unique, name: "u_old", definition: "UNIQUE (a)")])
        XCTAssertEqual(effects(compare([source], [target])), [
            "a": runs("ALTER COLUMN a DROP NOT NULL"),
            "b": runs("ALTER COLUMN b TYPE varchar(80), SET DEFAULT 'x'"),
            "new": runs("ADD COLUMN new"),
            "old": Effect(summary: "DROP COLUMN old", outcome: .commentedOut(losesData: true)),
            "i_new": runs("CREATE INDEX i_new"),
            "i": runs("DROP INDEX i, CREATE INDEX i"),
            "renamed": runs("RENAME TO renamed"),
            "i_old": Effect(summary: "DROP INDEX i_old", outcome: .commentedOut(losesData: false)),
            "c_new": runs("ADD CONSTRAINT c_new"),
            "u_old": Effect(summary: "DROP CONSTRAINT u_old", outcome: .commentedOut(losesData: false)),
        ])
    }

    func testMySQL() {
        let source = table("t", engine: .mysql, [.init(name: "a", type: "int"), .init(name: "new", type: "int")])
        let target = table("t", engine: .mysql, [.init(name: "a", type: "bigint"), .init(name: "old", type: "int")])
        let expected = ["a": runs("MODIFY COLUMN a"), "new": runs("ADD COLUMN new"),
                        "old": Effect(summary: "DROP COLUMN old", outcome: .commentedOut(losesData: true))]
        let comparison = compare([source], [target], engine: .mysql)
        XCTAssertEqual(effects(comparison), expected)
        XCTAssertEqual(effects(comparison, statements: ["t": "CREATE TABLE `t` (\n  `a` int,\n  `new` int\n)"]), expected)
    }

    func testSQLiteLeavesMostToTheUser() {
        let source = table("t", engine: .sqlite, [.init(name: "a", type: "INT"), .init(name: "new", type: "INT")],
                           createSQL: "CREATE TABLE t (a INT, new INT)")
        let target = table("t", engine: .sqlite, [.init(name: "a", type: "TEXT")], createSQL: "CREATE TABLE t (a TEXT)")
        XCTAssertEqual(effects(compare([source], [target], engine: .sqlite)),
                       ["a": Effect(summary: "", outcome: .byHand), "new": runs("ADD COLUMN new")])
    }

    func testEnumsAndViews() {
        func describe(_ labels: [String], _ query: String) -> SchemaDescription {
            SchemaDescription(engine: .postgres, schemas: ["public"],
                              tables: [Table(name: .init(schema: "public", name: "v"), kind: .view, query: query)],
                              enums: [.init(name: .init(schema: "public", name: "mood"), labels: labels)])
        }
        func summaries(_ from: SchemaDescription, _ to: SchemaDescription) -> [Effect?] {
            let comparison = SchemaComparison(source: from, target: to)
            return comparison.objects.map { SchemaSyncScript.effects(on: $0, in: comparison)[$0.items[0].id] }
        }
        let old = describe(["a"], "SELECT 1"), new = describe(["a", "b"], "SELECT 2")
        XCTAssertEqual(summaries(new, old), [runs("CREATE OR REPLACE VIEW"), runs("ADD VALUE 'b' AFTER 'a'")])
        XCTAssertEqual(summaries(old, new), [runs("CREATE OR REPLACE VIEW"), Effect(summary: "", outcome: .byHand)])
    }

    func testTheScriptCountsWhatRunsAndWhatDoesNot() {
        let comparison = compare(
            [table("kept", [.init(name: "id", type: "bigint")]), table("new")],
            [table("kept", [.init(name: "id", type: "integer"), .init(name: "old", type: "text")],
                   indexes: [.init(name: "i", body: "USING btree (id)")]), table("gone")])
        let script = SchemaSyncScript.script(for: comparison, sourceName: "a", targetName: "b")
        XCTAssertEqual(script.statementCount, 2, script.text)
        XCTAssertTrue(script.isTransactional)
        XCTAssertEqual(script.removals.map(\.losesData), [true, false, true])
        XCTAssertEqual(script.removals.map(\.sql).filter { $0.hasPrefix("DROP TABLE") }, ["DROP TABLE \"public\".\"gone\";"])
        XCTAssertEqual(script.leadingCount, 0)
        XCTAssertFalse(script.hasManualSteps)

        let none = SchemaSyncScript.script(for: comparison, objects: [], sourceName: "a", targetName: "b")
        XCTAssertEqual(none.statementCount, 0)
        XCTAssertEqual(none.removals, [])
        XCTAssertFalse(none.isTransactional)
    }

    func testDependents() {
        func reference(_ definition: String) -> [SchemaDescription.Constraint] { [.init(kind: .foreignKey, name: "fk", definition: definition)] }
        let comparison = compare([], [
            table("coupon", constraints: reference("FOREIGN KEY (id) REFERENCES public.coupon(id)")),
            table("coupon_use", constraints: reference("FOREIGN KEY (id) REFERENCES public.coupon(id)")),
            table("elsewhere", constraints: reference("FOREIGN KEY (id) REFERENCES other.coupon(id)")),
            table("longer", constraints: reference("FOREIGN KEY (id) REFERENCES public.coupon_use(id)")),
        ])
        XCTAssertEqual(comparison.dependents(of: comparison.objects[0]).map(\.name), ["coupon_use"])
        let mysql = compare([], [table("a", engine: .mysql),
                                 table("b", engine: .mysql, constraints: reference("FOREIGN KEY (`id`) REFERENCES `a` (`id`)"))], engine: .mysql)
        XCTAssertEqual(mysql.dependents(of: mysql.objects[0]).map(\.name), ["b"])
    }

    func testWhatIsAlikeIsListed() {
        let comparison = compare([table("b"), table("a"), table("x")], [table("a"), table("b")])
        XCTAssertEqual(comparison.identical.map(\.name.name), ["a", "b"])
        XCTAssertEqual(comparison.reversed().identical, comparison.identical)
    }
}
