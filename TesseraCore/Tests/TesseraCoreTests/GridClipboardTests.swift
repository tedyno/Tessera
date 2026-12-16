import XCTest
@testable import DBKit

final class GridClipboardTests: XCTestCase {

    private let columns = [
        ColumnDescriptor(name: "id", typeName: "integer"),
        ColumnDescriptor(name: "name", typeName: "text"),
    ]

    func testTSVJoinsRaggedRowsAndBlanksNulls() {
        let text = GridClipboard.text(format: .tsv, columns: columns,
                                      matrix: [["1", "Alice"], [nil]], table: "t", dialect: PostgresDialect())
        XCTAssertEqual(text, "1\tAlice\n")
    }

    func testCSVEscapesDelimitersQuotesAndNewlines() {
        let text = GridClipboard.text(
            format: .csv, columns: columns,
            matrix: [["1", "a,b"], ["2", "say \"hi\""], ["3", "two\nlines"], ["4", nil]],
            table: "t", dialect: PostgresDialect())
        XCTAssertEqual(text, #"""
        id,name
        1,"a,b"
        2,"say ""hi"""
        3,"two
        lines"
        4,
        """#)
    }

    func testJSONTypesNumbersAndNulls() throws {
        let text = try XCTUnwrap(GridClipboard.text(
            format: .json, columns: columns,
            matrix: [["1", "Alice"], ["2", nil]], table: "t", dialect: PostgresDialect()))
        let objects = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(text.utf8)) as? [[String: Any]])
        XCTAssertEqual(objects.count, 2)
        XCTAssertEqual(objects[0]["id"] as? Int, 1)
        XCTAssertEqual(objects[0]["name"] as? String, "Alice")
        XCTAssertTrue(objects[1]["name"] is NSNull)
    }

    func testJSONKeepsLargeDecimalPrecision() {
        let value = GridClipboard.jsonValue("12345678901234567890.5",
                                            typeName: "numeric")
        XCTAssertEqual(value as? NSDecimalNumber,
                       NSDecimalNumber(string: "12345678901234567890.5"))
    }

    func testInsertQuotesByColumnTypeAndEscapes() {
        let text = GridClipboard.text(
            format: .insert, columns: columns,
            matrix: [["1", "O'Brien"], ["2", nil]], table: "public.users", dialect: PostgresDialect())
        XCTAssertEqual(text, """
        INSERT INTO public.users (id, name) VALUES (1, 'O''Brien');
        INSERT INTO public.users (id, name) VALUES (2, NULL);
        """)
    }

    func testInsertQuotesColumnNamesAndEscapesForTheEngine() {
        let columns = [ColumnDescriptor(name: "order", typeName: "varchar")]
        XCTAssertEqual(GridClipboard.text(format: .insert, columns: columns, matrix: [[#"C:\"#]],
                                          table: "`t`", dialect: MySQLDialect()),
                       #"INSERT INTO `t` (`order`) VALUES ('C:\\');"#)
        XCTAssertEqual(GridClipboard.text(format: .insert, columns: columns, matrix: [[#"C:\"#]],
                                          table: "t", dialect: PostgresDialect()),
                       #"INSERT INTO t ("order") VALUES ('C:\');"#)
    }

    func testCSVQuotesWindowsLineBreaks() {
        XCTAssertEqual(ResultExport.escapeCSV("a\r\nb"), "\"a\r\nb\"")
        XCTAssertEqual(GridClipboard.csvField("a\r\nb"), "\"a\r\nb\"")
    }

    func testTSVBlockSurvivesTabsBreaksAndQuotes() {
        let matrix = [["a\tb", "two\nlines", "\"quoted\""], ["win\r\ndows", "plain \"inner\"", ""]]
        let text = GridClipboard.text(format: .tsv, columns: columns, matrix: matrix,
                                      table: "t", dialect: PostgresDialect())
        XCTAssertEqual(text.map(GridClipboard.parseTSV), matrix)
    }

    func testOneCellIsCopiedVerbatim() {
        XCTAssertEqual(GridClipboard.text(format: .tsv, columns: columns, matrix: [["a\tb\n\"c\""]],
                                          table: "t", dialect: PostgresDialect()), "a\tb\n\"c\"")
    }

    func testParsesForeignTSV() {
        XCTAssertEqual(GridClipboard.parseTSV("1\t2\r\n3\t4\r\n"), [["1", "2"], ["3", "4"]])
        XCTAssertEqual(GridClipboard.parseTSV("1\r2"), [["1"], ["2"]])
        XCTAssertEqual(GridClipboard.parseTSV("5\" pipe\t\"un\"even"), [["5\" pipe", "\"un\"even"]])
        XCTAssertEqual(GridClipboard.parseTSV("\"open"), [["\"open"]])
        XCTAssertEqual(GridClipboard.parseTSV("a\n\nb"), [["a"], [""], ["b"]])
        XCTAssertEqual(GridClipboard.parseTSV(""), [[""]])
    }
}
