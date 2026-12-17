import XCTest
@testable import DBKit

final class QueryResultTests: XCTestCase {
    func testCountOfRowsIsWhatAStatementReturnedOrChanged() {
        let one = [[Cell("1")]]
        XCTAssertEqual(QueryResult(rows: one, returnsRows: true).countOfRows, 1)
        XCTAssertEqual(QueryResult(rowsAffected: 3).countOfRows, 3)
        // UPDATE … RETURNING that found nothing.
        XCTAssertEqual(QueryResult(rowsAffected: 0, returnsRows: true).countOfRows, 0)
        XCTAssertNil(QueryResult().countOfRows)
    }
}
