import XCTest
@testable import DBKit

/// Which tables a statement uses, under which names, and that what completion inserts
/// is SQL the server accepts.
final class SQLCompletionContextTests: XCTestCase {

    private func col(_ name: String, _ type: String = "int8", pk: Bool = false,
                     ref: (String, String)? = nil) -> SchemaColumn {
        SchemaColumn(name: name, dataType: type, isPrimaryKey: pk, isForeignKey: ref != nil,
                     isNullable: true,
                     references: ref.map { ForeignKeyTarget(schema: "public", table: $0.0, column: $0.1) })
    }

    private func makeEngine(_ kind: DatabaseKind = .postgres) -> SQLCompletionEngine {
        let tables = [
            SchemaTable(name: "customers", columns: [col("id", pk: true), col("email", "text")]),
            SchemaTable(name: "orders", columns: [
                col("id", pk: true), col("status", "text"),
                col("customer_id", ref: ("customers", "id")),
                col("billing_id", ref: ("address", "id")), col("shipping_id", ref: ("address", "id")),
            ]),
            SchemaTable(name: "address", columns: [col("id", pk: true), col("city", "text")]),
            SchemaTable(name: "employee", columns: [
                col("id", pk: true), col("name", "text"), col("manager_id", ref: ("employee", "id")),
            ]),
            SchemaTable(name: "order_note", columns: [col("id", pk: true), col("order_id", ref: ("orders", "id"))]),
            SchemaTable(name: "Invoice", columns: [col("Id", pk: true), col("order_id", ref: ("orders", "id"))]),
            SchemaTable(name: "users", columns: [col("id", pk: true), col("login", "text")]),
        ]
        let sales = [
            SchemaTable(name: "users", columns: [col("id", pk: true), col("region", "text")]),
            SchemaTable(name: "deal", columns: [col("id", pk: true), col("amount", "numeric")]),
        ]
        return SQLCompletionEngine(schema: DatabaseTree(databaseName: "shop", schemas: [
            SchemaNamespace(name: "public", tables: tables),
            SchemaNamespace(name: "sales", tables: sales),
        ]), engine: kind)
    }

    /// Completes at the `|` in `text`.
    private func complete(_ text: String, forced: Bool = true, engine: DatabaseKind = .postgres)
        -> [SQLCompletionItem] { run(text, forced: forced, engine: engine).items }

    private func run(_ text: String, forced: Bool = true, engine: DatabaseKind = .postgres)
        -> (text: String, range: NSRange, items: [SQLCompletionItem]) {
        let caret = (text as NSString).range(of: "|").location
        let sql = text.replacingOccurrences(of: "|", with: "")
        let result = makeEngine(engine).complete(text: sql, caret: caret, forced: forced)
        return (sql, result.range, result.items)
    }

    /// The text after picking the candidate labelled `label`.
    private func pick(_ label: String, in text: String, where matches: (SQLCompletionItem) -> Bool = { _ in true },
                      engine: DatabaseKind = .postgres) -> String? {
        let result = run(text, engine: engine)
        return result.items.first { $0.label == label && matches($0) }.map {
            (result.text as NSString).replacingCharacters(in: result.range, with: $0.insert)
        }
    }

    private func renames(_ text: String) -> [SQLCompletionItem.Rename] {
        makeEngine().pendingAliasRewrites(text: text, caret: (text as NSString).length)
    }

    // MARK: Tables in use

    func testAliasesOfOtherStatementsDontCount() {
        let labels = complete("select o.| from orders o; select * from customers o").map(\.label)
        XCTAssertTrue(labels.contains("status"))
        XCTAssertFalse(labels.contains("email"))
    }

    func testCommaSeparatedTablesHaveAliases() {
        XCTAssertTrue(complete("select c.| from orders o, customers c").contains { $0.label == "email" })
        XCTAssertTrue(complete("select a.| from orders o, customers as c, address a").contains { $0.label == "city" })
    }

    func testSchemaPicksTheTable() {
        XCTAssertEqual(complete("select u.| from sales.users u").map(\.label), ["id", "region"])
        XCTAssertEqual(complete("select u.| from public.users u").map(\.label), ["id", "login"])
        XCTAssertEqual(complete("select u.| from users u").map(\.label), ["id", "login"])
        XCTAssertEqual(complete("select * from sales.users where sales.users.|").map(\.label), ["id", "region"])
    }

    func testQuotedNamesResolve() {
        XCTAssertTrue(complete(#"select "Invoice".| from "Invoice""#).contains { $0.label == "order_id" })
        XCTAssertTrue(complete(#"select "X y".| from orders "X y""#).contains { $0.label == "status" })
    }

    func testFromInsideAFunctionIsNotASource() {
        XCTAssertEqual(renames("select extract(year from orders.id) and orders.x "), [])
        XCTAssertEqual(renames("select 1 from orders where a is distinct from address b "), [])
    }

    func testRecursiveCTEIsOffered() {
        XCTAssertTrue(complete("with recursive walk(n) as (select 1) select * from wa|").contains { $0.label == "walk" })
        XCTAssertTrue(complete("with a as materialized (select 1), bcd as (select 2) select * from bc|")
            .contains { $0.label == "bcd" })
    }

    func testNothingInsideAComment() {
        XCTAssertTrue(complete("select 1 -- sel|").isEmpty)
        XCTAssertTrue(complete("/* sel| */ select 1").isEmpty)
        XCTAssertFalse(complete("/* x */sel|").isEmpty)
        XCTAssertFalse(complete("-- x\nsel|").isEmpty)
    }

    // MARK: Alias rewrites

    func testKeywordAfterATableIsNotItsAlias() {
        XCTAssertEqual(renames("insert into orders select orders.id from address "), [])
        XCTAssertEqual(renames("select orders.id from orders except select 1 "), [])
        XCTAssertEqual(renames("select orders.id from orders tablesample system (1) "), [])
        XCTAssertEqual(renames("insert into orders default values "), [])
    }

    func testAliasOfOneTableNamedLikeAnotherIsLeftAlone() {
        // `address` already means `orders` here.
        XCTAssertFalse(renames("select address.id from orders address join address x on true ")
            .contains { $0.from == "address" })
    }

    // MARK: Ambiguous columns

    func testColumnInTwoTablesIsOfferedForBoth() {
        let inserts = complete("select i| from orders o join customers c on true").map(\.insert)
        XCTAssertTrue(inserts.contains("o.id"), "\(inserts)")
        XCTAssertTrue(inserts.contains("c.id"), "\(inserts)")
    }

    func testSelfJoinOffersBothSides() {
        let inserts = complete("select nam| from employee e join employee m on true").map(\.insert)
        XCTAssertTrue(inserts.contains("e.name") && inserts.contains("m.name"), "\(inserts)")
    }

    func testUnaliasedQualifierIsQuoted() {
        XCTAssertTrue(complete(#"select * from "Invoice" join orders o on |"#)
            .contains { $0.insert == #"o.id = "Invoice".order_id"# })
    }

    // MARK: Smart JOIN

    func testTwoForeignKeysAreAlternatives() {
        let inserts = complete("select * from orders o join add|").map(\.insert)
        XCTAssertTrue(inserts.contains("address a ON a.id = o.billing_id"), "\(inserts)")
        XCTAssertTrue(inserts.contains("address a ON a.id = o.shipping_id"), "\(inserts)")
        XCTAssertFalse(inserts.contains { $0.contains(" AND ") })
        XCTAssertFalse(complete("select * from orders o join address a on |").contains { $0.insert.contains(" AND ") })
    }

    func testSelfReferencingTable() {
        let items = complete("select employee.name from employee join emplo|").filter { $0.kind == .join }
        XCTAssertEqual(Set(items.map(\.insert)), ["employee e ON e.manager_id = employee.id",
                                                  "employee e ON e.id = employee.manager_id"])
        // `employee.` still means the first one.
        XCTAssertTrue(items.allSatisfy { $0.renameQualifier == nil })
    }

    func testGeneratedAliasIsNeverAKeyword() {
        let insert = complete("select * from orders o join order_n|").first { $0.kind == .join }?.insert
        XCTAssertEqual(insert, "order_note on2 ON on2.order_id = o.id")
    }

    func testConditionJoinsTheTableBeforeTheCaret() {
        let inserts = complete("select * from orders o join customers c on | join address a on true").map(\.insert)
        XCTAssertTrue(inserts.contains("c.id = o.customer_id"), "\(inserts)")
        XCTAssertFalse(inserts.contains { $0.contains("a.id = ") })
    }

    // MARK: What gets inserted

    func testRestOfAKeywordAlreadyStarted() {
        XCTAssertEqual(pick("IS NULL", in: "select * from orders where status is n|"),
                       "select * from orders where status is null")
        XCTAssertEqual(pick("IS NOT NULL", in: "select * from orders where status is not n|"),
                       "select * from orders where status is not null")
        XCTAssertEqual(pick("GROUP BY", in: "select * from orders GROUP B|"), "select * from orders GROUP BY")
        XCTAssertEqual(pick("ORDER BY", in: "select * from orders ORDER |"), "select * from orders ORDER BY")
        XCTAssertEqual(pick("IS NULL", in: "select * from orders where status nul|"),
                       "select * from orders where status is null")
        XCTAssertNil(pick("IS NOT NULL", in: "select * from orders where status is nu|"))
    }

    func testFunctionBeforeAParenthesis() {
        XCTAssertEqual(pick("COUNT(", in: "select cou|(id) from orders"), "select count(id) from orders")
    }

    func testTableOutsideTheDefaultSchemaIsQualified() {
        XCTAssertEqual(pick("deal", in: "select * from de|"), "select * from sales.deal")
        XCTAssertEqual(pick("deal", in: "select * from orders o join de|"),
                       "select * from orders o join sales.deal d")
        XCTAssertEqual(pick("deal", in: "select * from sales.de|"), "select * from sales.deal")
        XCTAssertEqual(pick("orders", in: "select * from ord|"), "select * from orders")
    }

    func testNameStartedWithAQuote() {
        XCTAssertEqual(pick("Invoice", in: #"select * from "Inv|"#), #"select * from "Invoice""#)
        XCTAssertEqual(pick("Invoice", in: #"select * from "Inv|""#), #"select * from "Invoice""#)
        XCTAssertFalse(complete(#"select "sel|"#).contains { $0.kind == .keyword })
        XCTAssertEqual(pick("orders", in: "select * from `ord|", engine: .mysql), "select * from orders")
    }

    func testAliasedTableWithSchemaIsRewrittenWhole() {
        XCTAssertEqual(pick("region", in: "select sales.users.reg| from sales.users u"),
                       "select u.region from sales.users u")
    }

    func testAllColumnsOnlyWhenAllAreKnown() {
        XCTAssertFalse(complete("with c as (select 1) select | from orders o join c on true")
            .contains { $0.label == "∗ all columns" })
        XCTAssertFalse(complete("select | from orders o, (select 1) s").contains { $0.label == "∗ all columns" })
        XCTAssertEqual(complete("select | from customers a, customers b").first { $0.label == "∗ all columns" }?.insert,
                       "a.id, a.email, b.id, b.email")
    }

    // MARK: Filter

    func testFilterRestOfKeywordAndSchema() {
        let engine = makeEngine()
        let null = engine.completeFilter(text: "status is n", caret: 11, table: "orders", forced: false).items
        XCTAssertEqual(null.first { $0.label == "IS NULL" }?.insert, "null")
        let sales = engine.completeFilter(text: "r", caret: 1, table: "users", schema: "sales", forced: false).items
        XCTAssertEqual(sales.first?.label, "region")
        XCTAssertTrue(engine.completeFilter(text: "id = 1 -- r", caret: 11, table: "users", forced: false).items.isEmpty)
    }

    // MARK: Robustness

    /// Half-written SQL is what completion sees most of the time.
    func testAnyTextAndCaret() {
        let pieces = ["select", "from", "orders", "o", ".", ",", "(", ")", "join", "on", "\"", "`", "'", "--", "/*",
                      "*/", "\n", ";", "with", "as", "update", "set", "sales", "\"Invoice\"", "is", "n", "1", "😀", "$$",
                      "using", "lateral", "group", "ž", "=", "insert into", "extract("]
        var random = SeededRandom(state: 42)
        for kind in [DatabaseKind.postgres, .mysql, .sqlite, .redis] {
            let engine = makeEngine(kind)
            for _ in 0..<100 {
                let text = (0..<Int.random(in: 1...12, using: &random))
                    .map { _ in pieces.randomElement(using: &random)! }
                    .joined(separator: Bool.random(using: &random) ? " " : "")
                let length = (text as NSString).length
                for caret in 0...length {
                    let result = engine.complete(text: text, caret: caret, forced: true)
                    XCTAssertTrue(result.range.location >= 0 && result.range.upperBound <= length, text)
                    XCTAssertTrue(result.range.location <= caret && caret <= result.range.upperBound, text)
                    for rename in engine.pendingAliasRewrites(text: text, caret: caret) {
                        _ = engine.rename(text: text, from: rename.from, to: rename.to, caret: caret,
                                          excluding: NSRange(location: caret, length: 0))
                    }
                }
                _ = engine.statementScope(text)
            }
        }
    }

    func testLargeScriptStaysFast() {
        let script = String(repeating: "select o.id, c.email from orders o join customers c on c.id = o.customer_id;\n",
                            count: 1_500) + "select o. from orders o"
        let caret = (script as NSString).length - "from orders o".count - 1
        let engine = makeEngine()
        let start = Date()
        for _ in 0..<10 { XCTAssertFalse(engine.complete(text: script, caret: caret, forced: false).items.isEmpty) }
        let each = Date().timeIntervalSince(start) / 10
        print("completion in a \(script.utf8.count / 1024) KB script: \(Int(each * 1000)) ms")
        XCTAssertLessThan(each, 1)
    }
}

private struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 31)
    }
}
