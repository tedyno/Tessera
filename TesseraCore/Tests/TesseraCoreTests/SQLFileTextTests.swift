import XCTest
@testable import DBKit

final class SQLFileTextTests: XCTestCase {
    func testDecodesWhateverToolSavedTheFile() {
        let text = "SELECT 'čaj';"
        XCTAssertEqual(SQLFileText.decode(Data(text.utf8)), text)
        XCTAssertEqual(SQLFileText.decode(Data([0xEF, 0xBB, 0xBF] + text.utf8)), text, "no mark left in the statement")
        XCTAssertEqual(SQLFileText.decode(Data([0xFF, 0xFE]) + text.data(using: .utf16LittleEndian)!), text)
        XCTAssertEqual(SQLFileText.decode(Data([0xFE, 0xFF]) + text.data(using: .utf16BigEndian)!), text)
        XCTAssertEqual(SQLFileText.decode(Data("SELECT 'caf".utf8 + [0xE9] + "';".utf8)), "SELECT 'café';")
        XCTAssertTrue(SQLFileText.decode(Data("SELECT '".utf8 + [0x81, 0xE9] + "';".utf8)).hasPrefix("SELECT '"))
    }
}
