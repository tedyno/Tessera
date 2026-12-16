import XCTest
@testable import DBKit

final class PlanParserTests: XCTestCase {

    private func jsonResult(_ text: String) -> QueryResult {
        QueryResult(columns: [ColumnDescriptor(name: "QUERY PLAN", typeName: "json")],
                    rows: [[Cell(text)]])
    }

    // MARK: PostgreSQL

    func testPostgresPlainPlanBuildsTreeWithCosts() {
        let plan = PlanParser.parse(result: jsonResult("""
        [{"Plan": {
            "Node Type": "Hash Join", "Join Type": "Left",
            "Total Cost": 100.5, "Plan Rows": 500, "Hash Cond": "(a.id = b.a_id)",
            "Plans": [
                {"Node Type": "Seq Scan", "Relation Name": "a",
                 "Total Cost": 20.0, "Plan Rows": 1000},
                {"Node Type": "Hash", "Total Cost": 60.0, "Plan Rows": 500,
                 "Plans": [
                    {"Node Type": "Index Scan", "Relation Name": "b",
                     "Index Name": "b_pkey", "Total Cost": 40.0, "Plan Rows": 500,
                     "Index Cond": "(a_id > 3)"}
                 ]}
            ]}}]
        """), format: .json, engine: .postgres)

        let root = try! XCTUnwrap(plan).root
        XCTAssertEqual(root.label, "Hash Join (Left)")
        XCTAssertEqual(root.estimatedCost, 100.5)
        XCTAssertEqual(root.detail, "Hash Cond: (a.id = b.a_id)")
        XCTAssertEqual(root.children.count, 2)
        XCTAssertEqual(root.children[0].relation, "a")
        let indexScan = root.children[1].children[0]
        XCTAssertEqual(indexScan.relation, "b · b_pkey")
        XCTAssertEqual(indexScan.detail, "Index Cond: (a_id > 3)")
        XCTAssertFalse(plan!.isAnalyzed)
        // Depth-first ids: root 0, seq scan 1, hash 2, index scan 3.
        XCTAssertEqual([root.id, root.children[0].id, root.children[1].id, indexScan.id],
                       [0, 1, 2, 3])
    }

    func testPostgresAnalyzePlanDerivesSelfTimeShareAndWarnings() {
        let plan = PlanParser.parse(result: jsonResult("""
        [{"Plan": {
            "Node Type": "Nested Loop", "Plan Rows": 10,
            "Actual Rows": 2000, "Actual Loops": 1, "Actual Total Time": 100.0,
            "Plans": [
                {"Node Type": "Seq Scan", "Relation Name": "big",
                 "Plan Rows": 50000, "Actual Rows": 50000, "Actual Loops": 1,
                 "Actual Total Time": 80.0},
                {"Node Type": "Index Scan", "Relation Name": "small",
                 "Plan Rows": 1, "Actual Rows": 1, "Actual Loops": 2000,
                 "Actual Total Time": 0.005}
            ]},
          "Planning Time": 0.2, "Execution Time": 101.0}]
        """), format: .json, engine: .postgres)

        let unwrapped = try! XCTUnwrap(plan)
        XCTAssertTrue(unwrapped.isAnalyzed)
        XCTAssertEqual(unwrapped.planningTimeMS, 0.2)
        XCTAssertEqual(unwrapped.executionTimeMS, 101.0)

        let root = unwrapped.root
        // Root inclusive 100, children inclusive 80 + 0.005×2000 = 90 → self 10.
        XCTAssertEqual(root.selfTimeMS!, 10.0, accuracy: 0.001)
        XCTAssertEqual(root.shareOfTotal!, 0.1, accuracy: 0.001)
        // 10 estimated vs 2000 actual → misestimate ≥ 10×.
        XCTAssertTrue(root.warnings.contains { if case .rowsMisestimate = $0 { true } else { false } })
        // Seq scan over 50k rows.
        XCTAssertTrue(root.children[0].warnings.contains(.sequentialScan))
        XCTAssertEqual(root.children[0].shareOfTotal!, 0.8, accuracy: 0.001)
        // Loops multiply actuals: 1 row × 2000 loops.
        XCTAssertEqual(root.children[1].actualRows, 2000)
    }

    func testGatherWorkersDoNotSumPastWallClock() {
        // Parallel loops run concurrently: the child's per-worker average must
        // not be multiplied into summed CPU time exceeding the whole query.
        let plan = PlanParser.parse(result: jsonResult("""
        [{"Plan": {
            "Node Type": "Gather", "Actual Rows": 90000, "Actual Loops": 1,
            "Actual Total Time": 120.0, "Plan Rows": 90000,
            "Plans": [
                {"Node Type": "Parallel Seq Scan", "Relation Name": "big",
                 "Plan Rows": 30000, "Actual Rows": 30000, "Actual Loops": 3,
                 "Actual Total Time": 100.0}
            ]},
          "Execution Time": 125.0}]
        """), format: .json, engine: .postgres)

        let root = try! XCTUnwrap(plan).root
        let scan = root.children[0]
        XCTAssertEqual(scan.actualTotalTimeMS, 100.0)   // per-worker, not ×3
        XCTAssertEqual(scan.actualRows, 90000)          // rows are disjoint → ×3
        XCTAssertEqual(root.selfTimeMS!, 20.0, accuracy: 0.001)
    }

    func testInitPlanChildIsNotSubtractedTwice() {
        // The CTE fill time reappears inside the consuming scan; subtracting
        // the InitPlan child too would clamp the parent's self time to zero.
        let plan = PlanParser.parse(result: jsonResult("""
        [{"Plan": {
            "Node Type": "Hash Join", "Actual Rows": 10, "Actual Loops": 1,
            "Actual Total Time": 90.0, "Plan Rows": 10,
            "Plans": [
                {"Node Type": "CTE Scan", "Parent Relationship": "InitPlan",
                 "Actual Rows": 100, "Actual Loops": 1, "Actual Total Time": 80.0,
                 "Plan Rows": 100},
                {"Node Type": "Seq Scan", "Relation Name": "t",
                 "Actual Rows": 100, "Actual Loops": 1, "Actual Total Time": 85.0,
                 "Plan Rows": 100}
            ]}}]
        """), format: .json, engine: .postgres)

        let root = try! XCTUnwrap(plan).root
        XCTAssertEqual(root.selfTimeMS!, 5.0, accuracy: 0.001)
        XCTAssertEqual(root.children[0].parentRelationship, "InitPlan")
    }

    func testSQLiteCorruptDuplicateIDsDoNotRecurseForever() {
        let result = QueryResult(
            columns: ["id", "parent", "notused", "detail"].map {
                ColumnDescriptor(name: $0, typeName: "int")
            },
            rows: [
                [Cell("1"), Cell("0"), Cell("0"), Cell("SCAN a")],
                [Cell("2"), Cell("1"), Cell("0"), Cell("SCAN b")],
                [Cell("1"), Cell("2"), Cell("0"), Cell("SCAN c")],
            ],
            isTruncated: false)
        // Must terminate (visited guard), whatever tree it settles on.
        _ = PlanParser.parse(result: result, format: .sqliteQueryPlan, engine: .sqlite)
    }

    func testPostgresSortSpillWarning() {
        let plan = PlanParser.parse(result: jsonResult("""
        [{"Plan": {"Node Type": "Sort", "Sort Method": "external merge",
                   "Sort Space Type": "Disk", "Plan Rows": 5}}]
        """), format: .json, engine: .postgres)
        XCTAssertEqual(try! XCTUnwrap(plan).root.warnings.filter { $0 == .spilledToDisk }.count, 2)
    }

    // MARK: MySQL / MariaDB

    func testMySQLNestedLoopPlan() {
        let plan = PlanParser.parse(result: jsonResult("""
        {"query_block": {
            "select_id": 1,
            "cost_info": {"query_cost": "180.50"},
            "nested_loop": [
                {"table": {"table_name": "orders", "access_type": "ALL",
                           "rows_examined_per_scan": 50000,
                           "cost_info": {"read_cost": "120.00"}}},
                {"table": {"table_name": "users", "access_type": "eq_ref",
                           "key": "PRIMARY", "rows_examined_per_scan": 1,
                           "attached_condition": "(users.active = 1)"}}
            ]}}
        """), format: .json, engine: .mysql)

        let root = try! XCTUnwrap(plan).root
        XCTAssertEqual(root.label, "Query Block")
        XCTAssertEqual(root.estimatedCost, 180.5)
        XCTAssertEqual(root.children.count, 1)
        let loop = root.children[0]
        XCTAssertEqual(loop.label, "Nested Loop")
        XCTAssertEqual(loop.children.map(\.label), ["orders (ALL)", "users (eq_ref)"])
        XCTAssertTrue(loop.children[0].warnings.contains(.sequentialScan))
        XCTAssertEqual(loop.children[1].relation, "PRIMARY")
        XCTAssertEqual(loop.children[1].detail, "(users.active = 1)")
        XCTAssertFalse(plan!.isAnalyzed)
    }

    func testMariaDBAnalyzePlanCarriesActuals() {
        let plan = PlanParser.parse(result: jsonResult("""
        {"query_block": {
            "select_id": 1, "r_total_time_ms": 42.5,
            "table": {"table_name": "events", "access_type": "ALL",
                      "rows": 1200, "r_rows": 15000, "r_total_time_ms": 40.0}}}
        """), format: .json, engine: .mariadb)

        let unwrapped = try! XCTUnwrap(plan)
        XCTAssertTrue(unwrapped.isAnalyzed)
        let table = unwrapped.root.children[0]
        XCTAssertEqual(table.actualRows, 15000)
        XCTAssertEqual(table.actualTotalTimeMS, 40.0)
        XCTAssertTrue(table.warnings.contains(.sequentialScan))
        // 1200 est vs 15000 actual → ≥10× misestimate.
        XCTAssertTrue(table.warnings.contains { if case .rowsMisestimate = $0 { true } else { false } })
    }

    /// What MariaDB 10.4 sends: one `table` key per joined table.
    func testMariaDBJoinKeepsEveryTable() throws {
        let plan = try XCTUnwrap(PlanParser.parse(result: jsonResult("""
        {"query_block": {"select_id": 1, "r_total_time_ms": 2.0, "filesort": {"temporary_table": {
            "table": {"table_name": "a", "access_type": "ALL", "rows": 900, "r_rows": 900, "r_total_time_ms": 0.5},
            "block-nl-join": {"table": {"table_name": "c", "access_type": "ALL", "rows": 5}},
            "table": {"table_name": "b", "access_type": "eq_ref", "key": "PRIMARY", "rows": 1,
                      "r_loops": 900, "r_rows": 0.5}}}}}
        """), format: .json, engine: .mariadb))
        XCTAssertEqual(plan.root.children.map(\.label), ["a (ALL)", "c (ALL)", "b (eq_ref)"])
        // Summed over the passes, as for the other servers; 0.5 against 1 is no misestimate.
        XCTAssertEqual(plan.root.children[2].actualRows, 450)
        XCTAssertEqual(plan.root.children[2].loops, 900)
        XCTAssertTrue(plan.root.children[2].warnings.isEmpty)
    }

    func testMariaDB11TimesAndCosts() throws {
        let plan = try XCTUnwrap(PlanParser.parse(result: jsonResult("""
        {"query_block": {"cost": 0.5, "r_total_time_ms": 3.0, "nested_loop": [
            {"table": {"table_name": "a", "access_type": "ALL", "cost": 0.2, "rows": 9, "r_rows": 9,
                       "r_table_time_ms": 1.5, "r_other_time_ms": 0.5}}]}}
        """), format: .json, engine: .mariadb))
        XCTAssertEqual(plan.root.estimatedCost, 0.5)
        let table = try XCTUnwrap(plan.root.children.first?.children.first)
        XCTAssertEqual(table.estimatedCost, 0.2)
        XCTAssertEqual(table.actualTotalTimeMS, 2.0)
    }

    func testMySQLPlanWithoutTablesFallsBack() {
        let plan = PlanParser.parse(result: jsonResult("""
        {"query_block": {"select_id": 1, "message": "No tables used"}}
        """), format: .json, engine: .mysql)
        XCTAssertNil(plan)
    }

    // MARK: MySQL EXPLAIN ANALYZE (TREE text)

    private func treeResult(_ text: String) -> QueryResult {
        QueryResult(columns: [ColumnDescriptor(name: "EXPLAIN", typeName: "text")],
                    rows: [[Cell(text)]])
    }

    func testMySQLTreeAnalyzeParsesMetricsSplitsLabelsAndDerivesTime() {
        // A real EXPLAIN ANALYZE: an index lookup fans out to 963k rows that the
        // filter then throws all but 413 of — the classic missing-index shape.
        let tree =
            "-> Filter: ((cast(visit.inserted_at as date) = '2026-08-07') and (visit.log_type = 'member_checkin') and ((visit.auto_status is null) or (visit.auto_status <> 'member-not-found')))  (cost=119076 rows=743877) (actual time=0.68..2302 rows=413 loops=1)\n" +
            "    -> Index lookup on visit using branch_id (branch_id = 164) (reverse)  (cost=119076 rows=1.67e+6) (actual time=0.676..2165 rows=963054 loops=1)"

        let unwrapped = try! XCTUnwrap(
            PlanParser.parse(result: treeResult(tree), format: .mysqlTree, engine: .mysql))
        XCTAssertTrue(unwrapped.isAnalyzed)

        let root = unwrapped.root
        XCTAssertEqual(root.label, "Filter")
        XCTAssertNil(root.relation)
        XCTAssertTrue(root.detail?.hasPrefix("((cast(visit.inserted_at as date)") == true)
        XCTAssertEqual(root.estimatedCost, 119076)
        XCTAssertEqual(root.estimatedRows, 743877)
        XCTAssertEqual(root.actualRows, 413)
        XCTAssertEqual(root.actualTotalTimeMS, 2302)

        let child = try! XCTUnwrap(root.children.first)
        XCTAssertEqual(root.children.count, 1)
        XCTAssertEqual(child.label, "Index lookup")
        XCTAssertEqual(child.relation, "visit · branch_id")
        XCTAssertEqual(child.detail, "(branch_id = 164) (reverse)")
        XCTAssertEqual(child.estimatedRows, 1_670_000)   // 1.67e+6
        XCTAssertEqual(child.actualRows, 963054)
        XCTAssertEqual(child.actualTotalTimeMS, 2165)

        // Self time = inclusive − child inclusive; the lookup is the hot node.
        XCTAssertEqual(root.selfTimeMS!, 137, accuracy: 0.001)
        XCTAssertGreaterThan(child.shareOfTotal ?? 0, 0.9)
        // 743877 estimated vs 413 actual → ≥10× misestimate on the filter.
        XCTAssertTrue(root.warnings.contains { if case .rowsMisestimate = $0 { true } else { false } })
        // Depth-first ids across the two nodes.
        XCTAssertEqual([root.id, child.id], [0, 1])
    }

    func testMySQLTreeBuildsDepthAndFlagsFullScan() {
        let tree =
            "-> Nested loop inner join  (cost=100 rows=10) (actual time=0.1..5.0 rows=8 loops=1)\n" +
            "    -> Table scan on big  (cost=50 rows=20000) (actual time=0.05..3.0 rows=20000 loops=1)\n" +
            "    -> Index lookup on small using pk (id = big.id)  (cost=5 rows=1) (actual time=0.001..0.002 rows=1 loops=20000)"

        let root = try! XCTUnwrap(
            PlanParser.parse(result: treeResult(tree), format: .mysqlTree, engine: .mysql)).root
        XCTAssertEqual(root.label, "Nested loop inner join")   // no "on"/":" → whole line
        XCTAssertEqual(root.children.count, 2)

        let scan = root.children[0]
        XCTAssertEqual(scan.label, "Table scan")
        XCTAssertEqual(scan.relation, "big")
        XCTAssertTrue(scan.warnings.contains(.sequentialScan))  // 20000 ≥ 10k rows

        let lookup = root.children[1]
        XCTAssertEqual(lookup.label, "Index lookup")
        XCTAssertEqual(lookup.relation, "small · pk")
        XCTAssertEqual(lookup.detail, "(id = big.id)")
        // Per-loop rows/time × loops: 1 × 20000 rows, 0.002 × 20000 ms.
        XCTAssertEqual(lookup.actualRows, 20000)
        XCTAssertEqual(lookup.actualTotalTimeMS!, 40, accuracy: 0.001)
    }

    func testMySQLTreeGarbageReturnsNil() {
        XCTAssertNil(PlanParser.parse(result: treeResult("Query plan text with no arrows"),
                                      format: .mysqlTree, engine: .mysql))
        XCTAssertNil(PlanParser.parse(result: QueryResult(),
                                      format: .mysqlTree, engine: .mysql))
    }

    // MARK: SQLite

    func testSQLiteQueryPlanRowsAssembleIntoTree() {
        let result = QueryResult(
            columns: ["id", "parent", "notused", "detail"].map {
                ColumnDescriptor(name: $0, typeName: "int")
            },
            rows: [
                [Cell("3"), Cell("0"), Cell("0"), Cell("SCAN orders")],
                [Cell("8"), Cell("3"), Cell("0"),
                 Cell("SEARCH users USING INDEX sqlite_autoindex_users_1 (id=?)")],
                [Cell("20"), Cell("0"), Cell("0"), Cell("USE TEMP B-TREE FOR ORDER BY")],
            ],
            isTruncated: false)

        let plan = PlanParser.parse(result: result, format: .sqliteQueryPlan, engine: .sqlite)
        let root = try! XCTUnwrap(plan).root
        // Two top-level rows → synthetic root.
        XCTAssertEqual(root.label, "Query Plan")
        XCTAssertEqual(root.children.map(\.label), ["SCAN orders", "USE TEMP B-TREE FOR ORDER BY"])
        XCTAssertTrue(root.children[0].warnings.contains(.sequentialScan))
        let search = root.children[0].children[0]
        XCTAssertTrue(search.label.hasPrefix("SEARCH users"))
        XCTAssertTrue(search.warnings.isEmpty)
        XCTAssertFalse(plan!.isAnalyzed)
    }

    func testSQLiteWarnsOnlyAboutTableScans() {
        func warns(_ details: String...) -> Bool {
            let rows = details.enumerated().map { [Cell("\($0 + 1)"), Cell("0"), Cell("0"), Cell($1)] }
            let columns = ["id", "parent", "notused", "detail"].map { ColumnDescriptor(name: $0, typeName: "int") }
            let plan = PlanParser.parse(result: QueryResult(columns: columns, rows: rows, isTruncated: false),
                                        format: .sqliteQueryPlan, engine: .sqlite)
            let root = plan!.root
            return (root.children.isEmpty ? [root] : root.children).contains { $0.warnings.contains(.sequentialScan) }
        }
        XCTAssertTrue(warns("SCAN t"))
        XCTAssertTrue(warns("SCAN order details"))
        for detail in ["SCAN t USING COVERING INDEX ti", "SCAN t USING INDEX ti", "SCAN (subquery-1)",
                       "SCAN CONSTANT ROW", "SCAN 2-ROW VALUES CLAUSE", "SCAN json_each VIRTUAL TABLE INDEX 1:"] {
            XCTAssertFalse(warns(detail), detail)
        }
        XCTAssertFalse(warns("MATERIALIZE recent", "SCAN recent"))
        XCTAssertFalse(warns("CO-ROUTINE recent", "SCAN recent AS r"))
    }

    // MARK: Failure modes

    func testGarbageAndEmptyInputsReturnNil() {
        XCTAssertNil(PlanParser.parse(result: jsonResult("not json"),
                                      format: .json, engine: .postgres))
        XCTAssertNil(PlanParser.parse(result: jsonResult("{}"),
                                      format: .json, engine: .postgres))
        XCTAssertNil(PlanParser.parse(result: jsonResult("[]"),
                                      format: .json, engine: .postgres))
        XCTAssertNil(PlanParser.parse(result: jsonResult("{}"),
                                      format: .json, engine: .mysql))
        XCTAssertNil(PlanParser.parse(result: QueryResult(),
                                      format: .json, engine: .postgres))
        XCTAssertNil(PlanParser.parse(result: QueryResult(),
                                      format: .sqliteQueryPlan, engine: .sqlite))
    }

    func testOversizedPayloadReturnsNil() {
        let huge = "[" + String(repeating: " ", count: PlanParser.maxPayloadBytes) + "]"
        XCTAssertNil(PlanParser.parse(result: jsonResult(huge),
                                      format: .json, engine: .postgres))
    }

    func testParsingIsDeterministic() {
        let text = """
        [{"Plan": {"Node Type": "Sort", "Custom A": 1, "Custom B": "x", "Zeta": true,
                   "Plans": [{"Node Type": "Seq Scan", "Relation Name": "t"}]}}]
        """
        let first = PlanParser.parse(result: jsonResult(text), format: .json, engine: .postgres)
        let second = PlanParser.parse(result: jsonResult(text), format: .json, engine: .postgres)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first?.root.extra.map(\.key), ["Custom A", "Custom B", "Zeta"])
    }
}
