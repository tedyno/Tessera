import XCTest
@testable import DBKit

final class SpotlightSearchTests: XCTestCase {
    private let profile = UUID()

    private func entry(_ kind: SpotlightEntry.Kind, _ title: String) -> SpotlightEntry {
        SpotlightEntry(kind: kind, profileID: profile, connectionName: kind == .connection ? title : "prod",
                       path: ["Work"],
                       schema: kind == .schema ? title : "public",
                       table: kind == .table || kind == .column || kind == .index ? (kind == .table ? title : "orders") : nil,
                       column: kind == .column ? title : nil,
                       indexName: kind == .index ? title : nil,
                       lowerTitle: title.lowercased())
    }

    func testMatchesAreSubstringsOfTheTitle() {
        let entries = [entry(.table, "orders"), entry(.table, "customers"), entry(.column, "order_id")]
        let hits = SpotlightSearch.matches(in: entries, needle: "order").map(\.title)
        XCTAssertEqual(Set(hits), ["orders", "order_id"])
    }

    func testEmptyNeedleMatchesNothing() {
        XCTAssertTrue(SpotlightSearch.matches(in: [entry(.table, "orders")], needle: "").isEmpty)
    }

    /// The point of the ranking: typing a full table name must not bury it under
    /// columns that merely contain it.
    func testExactMatchOutranksPrefixOutranksContains() {
        let entries = [entry(.column, "customer_orders"), entry(.table, "orders_archive"), entry(.table, "orders")]
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: "orders").map(\.title),
                       ["orders", "orders_archive", "customer_orders"])
    }

    func testEqualRankKeepsKindOrderThenName() {
        // All three merely contain the needle, so kind decides: schema, table, column.
        let entries = [entry(.column, "x_id_col"), entry(.schema, "x_id_schema"), entry(.table, "x_id_table")]
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: "x_id").map(\.kind),
                       [.schema, .table, .column])
    }

    func testResultsAreCapped() {
        let entries = (0..<200).map { entry(.table, "orders_\($0)") }
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: "orders", limit: 80).count, 80)
    }

    // MARK: Multi-word queries

    private func scoped(_ kind: SpotlightEntry.Kind, _ title: String, in connection: String,
                        table: String? = nil) -> SpotlightEntry {
        let parents = [connection, "public"] + (table.map { [$0] } ?? [])
        return SpotlightEntry(kind: kind, profileID: profile, connectionName: connection, path: ["Work"],
                              schema: "public", table: table ?? (kind == .table ? title : nil),
                              column: kind == .column ? title : nil, lowerTitle: title.lowercased(),
                              lowerContext: kind == .connection ? SpotlightEntry.foldContext(["Work"])
                                                                : SpotlightEntry.foldContext(["Work"] + parents))
    }

    private var twoConnections: [SpotlightEntry] {
        [scoped(.connection, "Enelink Prod", in: "Enelink Prod"),
         scoped(.connection, "Enelink Dev", in: "Enelink Dev"),
         scoped(.table, "user", in: "Enelink Prod"),
         scoped(.table, "orders", in: "Enelink Prod"),
         scoped(.column, "user_id", in: "Enelink Prod", table: "orders"),
         scoped(.table, "user", in: "Enelink Dev")]
    }

    /// The reported case: connection words narrow the table hit to that connection.
    func testLeadingWordsMatchTheEnclosingConnection() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "enelink prod user")
        XCTAssertEqual(hits.map(\.title), ["user", "user_id"])
        XCTAssertEqual(hits.map(\.connectionName), ["Enelink Prod", "Enelink Prod"])
    }

    /// Words that only hit the context must not list everything inside it.
    func testAWordMustHitTheTitle() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "enelink prod")
        XCTAssertEqual(hits.map(\.title), ["Enelink Prod"])
    }

    func testWordOrderDoesNotMatter() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "user prod")
        XCTAssertEqual(hits.map(\.title), ["user", "user_id"])
    }

    func testFolderPathIsContext() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "work orders")
        XCTAssertEqual(hits.map(\.title), ["orders"])
    }

    /// The newline separator keeps a word from spanning two enclosing names.
    func testContextWordDoesNotSpanNames() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "prodpublic user")
        XCTAssertTrue(hits.isEmpty)
    }

    // MARK: Typos

    private func found(_ term: String, in text: String) -> Bool {
        var fuzzy = FuzzyTerm(term)
        return fuzzy.isFound(in: text)
    }

    func testFuzzyTermToleratesOneTypo() {
        XCTAssertTrue(found("eneflink", in: "enelink prod"))     // insertion
        XCTAssertTrue(found("enelnik", in: "enelink prod"))      // adjacent swap
        XCTAssertTrue(found("enelinc", in: "enelink prod"))      // substitution
        XCTAssertTrue(found("enlink", in: "enelink prod"))       // deletion
        XCTAssertFalse(found("enxlxnk", in: "enelink prod"))     // two typos, short word
    }

    func testLongWordsTolerateTwoTypos() {
        XCTAssertTrue(found("datacolector", in: "datacollector prod"))
        XCTAssertTrue(found("datcolector", in: "datacollector prod"))
    }

    /// Under five letters a typo would match almost anything ("user" → any "ser").
    func testShortWordsMustMatchExactly() {
        XCTAssertFalse(found("usr", in: "user"))
        XCTAssertFalse(found("usre", in: "user"))
        XCTAssertFalse(found("user", in: "server_id"))
        XCTAssertTrue(found("use", in: "user"))
    }

    /// Distance is per Unicode scalar, so a missed háček is one typo, not two bytes.
    func testMissedDiacriticIsOneTypo() {
        XCTAssertTrue(found("uzivatel", in: "uživatel"))
        XCTAssertTrue(found("objednavky", in: "objednávky"))
    }

    /// Matching is byte-wise, so names and queries are folded to one form (NFC):
    /// a decomposed `é` in the schema must still match the composed one typed.
    func testDecomposedNameMatchesComposedQuery() {
        let decomposed = SpotlightEntry(kind: .table, profileID: profile, connectionName: "prod",
                                        path: [], schema: "public", table: "cafe\u{301}",
                                        lowerTitle: SpotlightSearch.fold("Cafe\u{301}"))
        let needle = SpotlightSearch.normalize("CAF\u{C9}")
        XCTAssertEqual(SpotlightSearch.matches(in: [decomposed], needle: needle).count, 1)
    }

    func testTypoNoiseFromShortWordsIsGone() {
        let entries = twoConnections + [scoped(.column, "server_id", in: "Enelink Prod", table: "orders")]
        let hits = SpotlightSearch.matches(in: entries, needle: "enelnik prod user")
        XCTAssertFalse(hits.map(\.title).contains("server_id"))
        XCTAssertEqual(hits.first?.title, "user")
    }

    /// Typo hits are ordered by how close they are before kind and name.
    func testCloserTypoHitsComeFirst() {
        let entries = [entry(.table, "a_warehoose_2"), entry(.table, "z_warehouse_2")]
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: "warehouse1").map(\.title),
                       ["z_warehouse_2", "a_warehoose_2"])
    }

    /// A newer keystroke cancels the scan; it must stop rather than run to the end.
    func testCancelledScanReturnsNothing() async {
        let entries = twoConnections
        let count = await Task { () -> Int in
            withUnsafeCurrentTask { $0?.cancel() }
            return SpotlightSearch.matches(in: entries, needle: "user").count
        }.value
        XCTAssertEqual(count, 0)
    }

    func testFuzzyTermFindsAnExactOccurrence() {
        XCTAssertTrue(found("orders", in: "customer_orders"))
    }

    func testFuzzyMatchDoesNotSpanANewline() {
        XCTAssertFalse(found("prodpublic", in: "prod\npublic"))
    }

    /// The reported case: a typo in the connection word still narrows the hit.
    func testTypoInContextWordFallsBackToFuzzy() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "eneflink prod user")
        XCTAssertEqual(hits.map(\.title), ["user", "user_id"])
        XCTAssertEqual(Set(hits.map(\.connectionName)), ["Enelink Prod"])
    }

    func testTypoInSingleWord() {
        let hits = SpotlightSearch.matches(in: twoConnections, needle: "ordres")
        XCTAssertEqual(hits.map(\.title), ["orders"])
    }

    /// An exact hit means the typo pass never runs, so near-misses don't dilute it.
    func testFuzzyPassOnlyRunsWithoutExactHits() {
        let entries = [entry(.table, "orders"), entry(.table, "ordres")]
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: "orders").map(\.title), ["orders"])
    }

    func testNormalizeTrimsAndFolds() {
        XCTAssertEqual(SpotlightSearch.normalize("  Orders  "), "orders")
    }

    /// Matching reads `lowerTitle`, which is folded once when the index is built —
    /// so a mixed-case query still has to find a lowercase entry.
    func testMatchingIsCaseInsensitiveThroughNormalize() {
        let entries = [entry(.table, "Orders")]
        XCTAssertEqual(SpotlightSearch.matches(in: entries, needle: SpotlightSearch.normalize("ORD")).count, 1)
    }
}
