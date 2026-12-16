import Foundation

/// Turns an EXPLAIN result fetched through the normal query path into a
/// `QueryPlan` tree. Every failure mode returns nil — the caller then shows the
/// raw grid unchanged, so a server version with an unexpected plan shape can
/// never regress below today's behavior.
public enum PlanParser {

    /// Refuse absurdly large plan payloads rather than parse them.
    static let maxPayloadBytes = 512 * 1024

    public static func parse(result: QueryResult, format: ExplainPlanFormat,
                             engine: DatabaseKind) -> QueryPlan? {
        switch format {
        case .json:
            guard let text = jsonPayload(from: result) else { return nil }
            switch engine {
            case .postgres:
                guard let data = text.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
                return postgresPlan(json)
            case .mysql, .mariadb:
                return JSONDocument(text, limit: maxPayloadBytes).flatMap(mysqlPlan)
            case .sqlite, .redis:
                return nil
            }
        case .sqliteQueryPlan:
            return sqlitePlan(result)
        case .mysqlTree:
            guard let text = jsonPayload(from: result) else { return nil }
            return mysqlTreePlan(text: text)
        }
    }

    /// The JSON document arrives as the cells of column 0 — normally one row,
    /// but a driver may split a large document across rows.
    private static func jsonPayload(from result: QueryResult) -> String? {
        guard !result.columns.isEmpty else { return nil }
        let text = result.rows.compactMap { $0.first?.text }.joined(separator: "\n")
        guard !text.isEmpty, text.utf8.count <= maxPayloadBytes else { return nil }
        return text
    }

    // MARK: - PostgreSQL (EXPLAIN (FORMAT JSON))

    private static func postgresPlan(_ json: Any) -> QueryPlan? {
        guard let top = (json as? [Any])?.first as? [String: Any],
              let planDict = top["Plan"] as? [String: Any] else { return nil }
        let root = postgresNode(planDict, underGather: false)
        return finish(root: root,
                      planningTimeMS: double(top["Planning Time"]),
                      executionTimeMS: double(top["Execution Time"]))
    }

    /// Keys mapped to first-class fields; everything else scalar goes to `extra`.
    private static let pgConsumedKeys: Set<String> = [
        "Node Type", "Join Type", "Relation Name", "Index Name", "Alias",
        "Plan Rows", "Actual Rows", "Actual Loops", "Total Cost", "Startup Cost",
        "Actual Total Time", "Actual Startup Time", "Plans", "Plan Width",
        "Parent Relationship", "Parallel Aware", "Async Capable",
    ]
    private static let pgDetailKeys = [
        "Index Cond", "Hash Cond", "Merge Cond", "Join Filter", "Filter",
        "Recheck Cond", "Sort Key", "Group Key",
    ]

    private static func postgresNode(_ dict: [String: Any], underGather: Bool) -> PlanNode {
        var label = (dict["Node Type"] as? String) ?? "?"
        if let join = dict["Join Type"] as? String, join != "Inner" {
            label += " (\(join))"
        }
        var relation = dict["Relation Name"] as? String
        if let index = dict["Index Name"] as? String {
            relation = relation.map { "\($0) · \(index)" } ?? index
        }

        var details: [String] = []
        for key in pgDetailKeys {
            if let value = dict[key] as? String {
                details.append("\(key): \(value)")
            } else if let list = dict[key] as? [Any] {
                let joined = list.compactMap { $0 as? String }.joined(separator: ", ")
                if !joined.isEmpty { details.append("\(key): \(joined)") }
            }
        }

        let loops = double(dict["Actual Loops"])
        var extra: [PlanField] = []
        var warnings: [PlanWarning] = []
        for (key, value) in dict {
            guard !pgConsumedKeys.contains(key), !pgDetailKeys.contains(key) else { continue }
            guard let scalar = scalarText(value) else { continue }
            extra.append(PlanField(key: key, value: scalar))
            if key == "Sort Method", scalar.lowercased().contains("external") {
                warnings.append(.spilledToDisk)
            }
            if key == "Sort Space Type", scalar == "Disk" {
                warnings.append(.spilledToDisk)
            }
        }
        extra.sort { $0.key < $1.key }

        let nodeType = (dict["Node Type"] as? String) ?? ""
        let isGather = nodeType.hasPrefix("Gather")
        let children = (dict["Plans"] as? [Any])?
            .compactMap { $0 as? [String: Any] }
            .map { postgresNode($0, underGather: isGather) } ?? []

        // "Actual Total Time" is a per-loop average. On the inner side of a
        // nested loop the loops run sequentially, so ×loops gives inclusive
        // time; under a Gather they are concurrent worker processes, and
        // multiplying would sum CPU time past the query's own wall clock —
        // keep the per-worker average there. Rows stay ×loops either way
        // (workers produce disjoint row sets).
        return PlanNode(
            label: label,
            relation: relation,
            parentRelationship: dict["Parent Relationship"] as? String,
            detail: details.isEmpty ? nil : details.joined(separator: " · "),
            estimatedRows: double(dict["Plan Rows"]),
            actualRows: multiplied(double(dict["Actual Rows"]), by: loops),
            estimatedCost: double(dict["Total Cost"]),
            actualTotalTimeMS: underGather
                ? double(dict["Actual Total Time"])
                : multiplied(double(dict["Actual Total Time"]), by: loops),
            loops: loops,
            warnings: warnings,
            extra: extra,
            children: children)
    }

    // MARK: - MySQL / MariaDB (EXPLAIN FORMAT=JSON, ANALYZE FORMAT=JSON)

    /// Containers that become labeled nodes. An empty label passes the children through.
    private static let mysqlContainers: [String: String] = [
        "nested_loop": "Nested Loop",
        "ordering_operation": "Ordering",
        "grouping_operation": "Grouping",
        "duplicates_removal": "Distinct",
        "windowing": "Window",
        "materialized_from_subquery": "Materialized Subquery",
        "attached_subqueries": "Attached Subqueries",
        "optimized_away_subqueries": "Optimized Away Subqueries",
        "union_result": "Union",
        "query_specifications": "",
        "subqueries": "Subqueries",
        "query_block": "",
    ]

    private static func mysqlPlan(_ json: JSONDocument) -> QueryPlan? {
        guard let block = json["query_block"], block.isObject else { return nil }
        var root = PlanNode(
            label: "Query Block",
            estimatedCost: costInfo(block),
            actualTotalTimeMS: block["r_total_time_ms"]?.double,
            children: mysqlNodes(in: block.members))
        guard containsTable(root) else { return nil }
        // A block that only wraps a single operation reads better collapsed.
        if root.children.count == 1, root.estimatedCost == nil, root.actualTotalTimeMS == nil {
            root = root.children[0]
        }
        return finish(root: root, planningTimeMS: nil, executionTimeMS: nil)
    }

    /// The plan nodes found in an object, in the order the server lists them — which is
    /// the order it joins them. MariaDB repeats the key `table` for every table of a
    /// join. Unknown containers are descended without creating a node, so newer server
    /// versions still yield their tables.
    private static func mysqlNodes(in members: [JSONDocument.Member]) -> [PlanNode] {
        members.flatMap { member -> [PlanNode] in
            if member.key == "table", member.value.isObject { return [mysqlTableNode(member.value)] }
            let inner = mysqlChildren(of: member.value)
            guard let label = mysqlContainers[member.key], !label.isEmpty, !inner.isEmpty else { return inner }
            return [PlanNode(label: label, children: inner)]
        }
    }

    private static func mysqlChildren(of value: JSONDocument) -> [PlanNode] {
        switch value {
        case .object(let members): mysqlNodes(in: members)
        case .array(let elements): elements.flatMap(mysqlChildren(of:))
        default: []
        }
    }

    private static let mysqlConsumedKeys: Set<String> = [
        "table_name", "access_type", "key", "rows_examined_per_scan", "rows",
        "r_rows", "r_loops", "r_total_time_ms", "cost_info", "cost", "attached_condition",
        "used_columns", "possible_keys", "key_length", "used_key_parts", "ref",
    ]

    private static func mysqlTableNode(_ table: JSONDocument) -> PlanNode {
        let name = table["table_name"]?.string ?? "?"
        let access = table["access_type"]?.string
        let estimated = table["rows_examined_per_scan"]?.double ?? table["rows"]?.double
        // MariaDB averages the rows over its passes, but sums the time.
        let loops = table["r_loops"]?.double
        let actual = multiplied(table["r_rows"]?.double, by: loops)

        var warnings: [PlanWarning] = []
        if access == "ALL", (actual ?? estimated ?? 0) >= 10_000 {
            warnings.append(.sequentialScan)
        }
        let rest = table.members.filter { !mysqlConsumedKeys.contains($0.key) }
        let extra = rest.compactMap { member in
            member.value.scalarText.map { PlanField(key: member.key, value: $0) }
        }.sorted { $0.key < $1.key }

        return PlanNode(
            label: access.map { "\(name) (\($0))" } ?? name,
            relation: table["key"]?.string,
            detail: table["attached_condition"]?.string,
            estimatedRows: estimated,
            actualRows: actual,
            estimatedCost: costInfo(table),
            actualTotalTimeMS: table["r_total_time_ms"]?.double ?? mariaDBTableTime(table),
            loops: loops,
            warnings: warnings,
            extra: extra,
            // Nested containers can live inside the table (materialized subqueries).
            children: mysqlNodes(in: rest))
    }

    /// MariaDB 10.5 split a table's time into reading it and everything done per row.
    private static func mariaDBTableTime(_ table: JSONDocument) -> Double? {
        guard let reading = table["r_table_time_ms"]?.double else { return nil }
        return reading + (table["r_other_time_ms"]?.double ?? 0)
    }

    /// MySQL renders costs as strings inside cost_info; MariaDB 11 as a number, `cost`.
    private static func costInfo(_ object: JSONDocument) -> Double? {
        let info = object["cost_info"]
        return info?["query_cost"]?.double ?? info?["read_cost"]?.double ?? object["cost"]?.double
    }

    private static func containsTable(_ node: PlanNode) -> Bool {
        if node.relation != nil || node.estimatedRows != nil || node.actualRows != nil
            || node.label.contains("(") { return true }
        return node.children.contains(where: containsTable)
    }

    // MARK: - MySQL (EXPLAIN ANALYZE, TREE text)

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // Patterns are literals compiled once; a failure here is a programming bug.
        try! NSRegularExpression(pattern: pattern)
    }
    /// The two trailing metric groups. Numbers may be scientific, with a signed
    /// exponent and in any field including loops ("1.67e+6", "loops=6.96e+6",
    /// "time=134e-6").
    private static let costRegex = regex(#"\(cost=([0-9.eE+-]+) rows=([0-9.eE+-]+)\)"#)
    private static let actualRegex =
        regex(#"\(actual time=([0-9.eE+-]+)\.\.([0-9.eE+-]+) rows=([0-9.eE+-]+) loops=([0-9.eE+-]+)\)"#)
    /// "<verb> on <table> [using <index>] <rest>" — the shape of scan/lookup rows.
    private static let onRegex = regex(#"^(.*?) on ([`"'\w$.]+)(?: using ([`"'\w$.]+))?(.*)$"#)

    private static func firstMatch(_ re: NSRegularExpression, _ text: String)
        -> (caps: [String?], range: Range<String.Index>)? {
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let range = Range(m.range, in: text) else { return nil }
        let caps = (0..<m.numberOfRanges).map { i -> String? in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
        return (caps, range)
    }

    /// Parses MySQL's indented `->` tree (the only shape EXPLAIN ANALYZE emits).
    /// Leading spaces before `-> ` give a node's depth; a trailing
    /// `(cost=… rows=…)` / `(actual time=a..b rows=r loops=l)` carries its metrics.
    /// Returns nil on anything unexpected so the raw grid still shows.
    private static func mysqlTreePlan(text: String) -> QueryPlan? {
        struct Raw { let depth: Int; var text: String }
        var raws: [Raw] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let str = String(line)
            guard let arrow = str.range(of: "-> ") else {
                // A wrapped continuation of the previous node (long conditions).
                let trimmed = str.trimmingCharacters(in: .whitespaces)
                if !raws.isEmpty, !trimmed.isEmpty { raws[raws.count - 1].text += " " + trimmed }
                continue
            }
            let indent = str.distance(from: str.startIndex, to: arrow.lowerBound)
            raws.append(Raw(depth: indent, text: String(str[arrow.upperBound...])))
        }
        guard !raws.isEmpty else { return nil }

        // Indentation nests: each node parents the following, more-indented lines.
        var index = 0
        func build(deeperThan depth: Int) -> [PlanNode] {
            var siblings: [PlanNode] = []
            while index < raws.count, raws[index].depth > depth {
                let raw = raws[index]
                index += 1
                var node = mysqlTreeNode(raw.text)
                node.children = build(deeperThan: raw.depth)
                siblings.append(node)
            }
            return siblings
        }
        let minDepth = raws.map(\.depth).min() ?? 0
        let tops = build(deeperThan: minDepth - 1)
        guard let first = tops.first else { return nil }
        let root = tops.count == 1 ? first : PlanNode(label: "Query Plan", children: tops)
        return finish(root: root, planningTimeMS: nil, executionTimeMS: nil)
    }

    private static func mysqlTreeNode(_ text: String) -> PlanNode {
        let costMatch = firstMatch(costRegex, text)
        let actualMatch = firstMatch(actualRegex, text)

        let estimatedCost = costMatch?.caps[1].flatMap(Double.init)
        let estimatedRows = costMatch?.caps[2].flatMap(Double.init)

        var actualTime: Double?
        var actualRows: Double?
        var loops: Double?
        if let a = actualMatch {
            loops = a.caps[4].flatMap(Double.init)
            // "actual time=a..b" is per-loop; ×loops gives inclusive wall time, and
            // its rows are per-loop too — mirrors the Postgres nested-loop handling.
            actualTime = multiplied(a.caps[2].flatMap(Double.init), by: loops)
            actualRows = multiplied(a.caps[3].flatMap(Double.init), by: loops)
        }

        // The label is everything before the first metric group; its own
        // parentheses ("(reverse)", a join cond) stay because the groups match exactly.
        var cut = text.endIndex
        if let r = costMatch?.range.lowerBound { cut = min(cut, r) }
        if let r = actualMatch?.range.lowerBound { cut = min(cut, r) }
        let rawLabel = String(text[..<cut]).trimmingCharacters(in: .whitespaces)

        let (name, relation, detail) = splitMysqlTreeLabel(rawLabel)
        var warnings: [PlanWarning] = []
        // A scan of "<temporary>" is MySQL reading its own GROUP BY/DISTINCT spool,
        // not a missing index — don't flag it as a full table scan.
        if name.hasPrefix("Table scan"), (actualRows ?? estimatedRows ?? 0) >= 10_000,
           !rawLabel.contains("temporary") {
            warnings.append(.sequentialScan)
        }
        return PlanNode(
            label: name.isEmpty ? rawLabel : name,
            relation: relation,
            detail: detail,
            estimatedRows: estimatedRows,
            actualRows: actualRows,
            estimatedCost: estimatedCost,
            actualTotalTimeMS: actualTime,
            loops: loops,
            warnings: warnings)
    }

    /// Splits "Index lookup on visit using branch_id (cond)" into a short label, a
    /// relation ("visit · branch_id"), and a detail; falls back to a "Prefix: detail"
    /// colon split (Filter/Sort/…), else keeps the whole line as the label.
    private static func splitMysqlTreeLabel(_ label: String) -> (String, String?, String?) {
        if let m = firstMatch(onRegex, label),
           let verb = m.caps[1]?.trimmingCharacters(in: .whitespaces),
           !verb.isEmpty, !verb.contains(": "),
           let table = m.caps[2] {
            let relation = m.caps[3].map { "\(table) · \($0)" } ?? table
            let rest = (m.caps[4] ?? "").trimmingCharacters(in: .whitespaces)
            return (verb, relation, rest.isEmpty ? nil : rest)
        }
        if let colon = label.range(of: ": ") {
            return (String(label[..<colon.lowerBound]),
                    nil,
                    String(label[colon.upperBound...]).trimmingCharacters(in: .whitespaces))
        }
        return (label, nil, nil)
    }

    // MARK: - SQLite (EXPLAIN QUERY PLAN)

    private static func sqlitePlan(_ result: QueryResult) -> QueryPlan? {
        func columnIndex(_ name: String) -> Int? {
            result.columns.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
        guard let idCol = columnIndex("id"), let parentCol = columnIndex("parent"),
              let detailCol = columnIndex("detail"), !result.rows.isEmpty else { return nil }

        struct Row { let id: Int; let parent: Int; let detail: String }
        var rows: [Row] = []
        for cells in result.rows {
            guard cells.indices.contains(idCol), cells.indices.contains(parentCol),
                  cells.indices.contains(detailCol),
                  let id = cells[idCol].text.flatMap(Int.init),
                  let parent = cells[parentCol].text.flatMap(Int.init),
                  let detail = cells[detailCol].text else { return nil }
            rows.append(Row(id: id, parent: parent, detail: detail))
        }

        // `SCAN recent` reads rows the query itself put together, not a table.
        let derived = Set(rows.compactMap { row -> String? in
            let words = row.detail.split(separator: " ", maxSplits: 1)
            return words.count == 2 && ["CO-ROUTINE", "MATERIALIZE"].contains(words[0]) ? String(words[1]) : nil
        })

        // Guards corrupt input (duplicate ids forming a cycle) from recursing
        // forever — real EXPLAIN QUERY PLAN ids are unique and increasing.
        func node(for row: Row, seen: Set<Int>) -> PlanNode {
            var seen = seen
            seen.insert(row.id)
            let children = rows
                .filter { $0.parent == row.id && !seen.contains($0.id) }
                .map { node(for: $0, seen: seen) }
            var warnings: [PlanWarning] = []
            if isSQLiteTableScan(row.detail, derived: derived) { warnings.append(.sequentialScan) }
            return PlanNode(label: row.detail, warnings: warnings, children: children)
        }

        let ids = Set(rows.map(\.id))
        let tops = rows.filter { !ids.contains($0.parent) }.map { node(for: $0, seen: []) }
        guard !tops.isEmpty else { return nil }
        let root = tops.count == 1 ? tops[0] : PlanNode(label: "Query Plan", children: tops)
        return finish(root: root, planningTimeMS: nil, executionTimeMS: nil)
    }

    /// Whether a plan row reads a table from end to end. Scans of an index, a virtual
    /// table, a constant, a subquery or a CTE aren't a missing index.
    private static func isSQLiteTableScan(_ detail: String, derived: Set<String>) -> Bool {
        guard detail.hasPrefix("SCAN ") else { return false }
        let source = detail.dropFirst(5)
        let words = source.split(separator: " ").map(String.init)
        guard let first = words.first, !source.hasPrefix("("), !derived.contains(String(source)) else { return false }
        // `SCAN 2-ROW VALUES CLAUSE`, `SCAN 3 CONSTANT ROWS`, `SCAN CONSTANT ROW`
        if words.suffix(2) == ["VALUES", "CLAUSE"] || words.contains("CONSTANT") { return false }
        return !derived.contains(first)
            && !source.contains(" VIRTUAL TABLE ")
            && !source.contains(" USING ")
    }

    // MARK: - Shared post-pass

    /// Assigns depth-first ids, derives self time and share-of-total, and adds
    /// the warnings that need both estimated and actual figures.
    private static func finish(root: PlanNode, planningTimeMS: Double?,
                               executionTimeMS: Double?) -> QueryPlan {
        var nextID = 0
        var isAnalyzed = false

        func annotate(_ node: PlanNode) -> PlanNode {
            var node = node
            node.id = nextID
            nextID += 1
            if node.actualRows != nil || node.actualTotalTimeMS != nil { isAnalyzed = true }

            if let inclusive = node.actualTotalTimeMS {
                // An InitPlan child (e.g. a materialized CTE) is timed again
                // inside the sibling that consumes it — subtracting it here
                // would count it twice and clamp this node's self time to 0.
                let childTime = node.children
                    .filter { $0.parentRelationship != "InitPlan" }
                    .compactMap(\.actualTotalTimeMS).reduce(0, +)
                node.selfTimeMS = max(0, inclusive - childTime)
            }
            // Compare like with like: actualRows is summed across loops while the
            // estimate is per-loop, so a nested-loop inner side (est 1, run a
            // million times) isn't a miss. And only data-access nodes carry a
            // meaningful estimate — a Sort/Limit/Aggregate's "actual rows" is its
            // post-processing output, not a planner selectivity miss.
            if let estimated = node.estimatedRows, let actual = node.actualRows,
               estimateIsMeaningful(for: node) {
                let perLoop = actual / max(node.loops ?? 1, 1)
                let factor = max(estimated, perLoop) / max(min(estimated, perLoop), 1)
                if factor >= 10 {
                    node.warnings.append(.rowsMisestimate(factor: factor))
                }
            }
            if node.label == "Seq Scan",
               (node.actualRows ?? node.estimatedRows ?? 0) >= 10_000,
               !node.warnings.contains(.sequentialScan) {
                node.warnings.append(.sequentialScan)
            }
            node.children = node.children.map(annotate)
            return node
        }

        var annotated = annotate(root)
        let total = annotated.actualTotalTimeMS ?? totalSelfTime(annotated)
        if total > 0 {
            annotated = applyShare(annotated, total: total)
        }
        return QueryPlan(root: annotated,
                         planningTimeMS: planningTimeMS,
                         executionTimeMS: executionTimeMS,
                         isAnalyzed: isAnalyzed)
    }

    /// A row estimate is only worth checking on data-access nodes. Post-processing
    /// nodes (Sort/Limit/Aggregate/…) report output shaped by LIMIT/grouping, not
    /// how well the planner guessed selectivity.
    private static func estimateIsMeaningful(for node: PlanNode) -> Bool {
        switch PlanOpKind.of(node) {
        case .fullScan, .indexAccess, .join, .filter, .subquery, .other: true
        case .sort, .limit, .aggregate, .materialize, .distinct, .hashBuild, .gather, .setOp, .window, .compute: false
        }
    }

    private static func totalSelfTime(_ node: PlanNode) -> Double {
        (node.selfTimeMS ?? 0) + node.children.map(totalSelfTime).reduce(0, +)
    }

    private static func applyShare(_ node: PlanNode, total: Double) -> PlanNode {
        var node = node
        if let selfTime = node.selfTimeMS {
            node.shareOfTotal = min(1, selfTime / total)
        }
        node.children = node.children.map { applyShare($0, total: total) }
        return node
    }

    // MARK: - Value coercion

    /// Numbers arrive as NSNumber from Postgres plans and as strings from
    /// MySQL's cost_info — accept both.
    private static func double(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    private static func multiplied(_ value: Double?, by factor: Double?) -> Double? {
        guard let value else { return nil }
        return value * max(factor ?? 1, 1)
    }

    private static func scalarText(_ value: Any) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            return number === kCFBooleanTrue || number === kCFBooleanFalse
                ? (number.boolValue ? "true" : "false")
                : number.stringValue
        }
        return nil
    }
}
