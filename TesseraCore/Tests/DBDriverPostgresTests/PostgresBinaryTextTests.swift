import XCTest
import NIOCore
import PostgresNIO
@testable import DBDriverPostgres

/// Binary wire format → display text, on hand-built buffers (no server needed).
/// `PostgresDriverTests.testBinaryTypesMatchServerText` checks the same against
/// a live server.
final class PostgresBinaryTextTests: XCTestCase {

    private func render(_ type: PostgresDataType, _ bytes: [UInt8]) -> String {
        PostgresDriver.binaryText(type, ByteBuffer(bytes: bytes))
    }

    private func int32(_ value: Int32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }

    // The two values from the original bug report.

    func testInetFromBugReport() {
        XCTAssertEqual(render(.inet, [0x02, 0x20, 0x00, 0x04, 0xac, 0x13, 0x00, 0x01]), "172.19.0.1")
    }

    func testTextArrayFromBugReport() {
        let bytes = int32(1) + int32(0) + int32(25) + int32(1) + int32(1) + int32(3) + Array("all".utf8)
        XCTAssertEqual(render(.textArray, bytes), "{all}")
    }

    // MARK: Arrays

    func testArrayNullsDimensionsAndBounds() {
        let ints = int32(1) + int32(1) + int32(23) + int32(3) + int32(1)
            + int32(4) + int32(7) + int32(-1) + int32(4) + int32(-2)
        XCTAssertEqual(render(.int4Array, ints), "{7,NULL,-2}")

        let matrix = int32(2) + int32(0) + int32(23) + int32(2) + int32(1) + int32(2) + int32(1)
            + [1, 2, 3, 4].flatMap { int32(4) + int32($0) }
        XCTAssertEqual(render(.int4Array, matrix), "{{1,2},{3,4}}")

        let shifted = int32(1) + int32(0) + int32(23) + int32(2) + int32(0)
            + int32(4) + int32(5) + int32(4) + int32(6)
        XCTAssertEqual(render(.int4Array, shifted), "[0:1]={5,6}")

        XCTAssertEqual(render(.textArray, int32(0) + int32(0) + int32(25)), "{}")
    }

    func testArrayRejectsTrailingBytesAndUndeclaredNulls() {
        let base = int32(1) + int32(0) + int32(23) + int32(1) + int32(1)
        XCTAssertNil(PostgresDriver.arrayText(ByteBuffer(bytes: base + int32(4) + int32(1) + [0])))
        // hasnull = 0 but the element is NULL.
        XCTAssertNil(PostgresDriver.arrayText(ByteBuffer(bytes: base + int32(-1))))
    }

    func testArrayQuote() {
        XCTAssertEqual(PostgresDriver.arrayQuote("plain"), "plain")
        XCTAssertEqual(PostgresDriver.arrayQuote(""), "\"\"")
        XCTAssertEqual(PostgresDriver.arrayQuote("null"), "\"null\"")
        XCTAssertEqual(PostgresDriver.arrayQuote("a b"), "\"a b\"")
        XCTAssertEqual(PostgresDriver.arrayQuote("a,b"), "\"a,b\"")
        XCTAssertEqual(PostgresDriver.arrayQuote(#"x"y\z"#), #""x\"y\\z""#)
        XCTAssertEqual(PostgresDriver.arrayQuote("a,b", delimiter: ";"), "a,b")
    }

    func testBoolElementsUseServerSpelling() {
        let bytes = int32(1) + int32(0) + int32(16) + int32(2) + int32(1)
            + int32(1) + [1] + int32(1) + [0]
        XCTAssertEqual(render(.boolArray, bytes), "{t,f}")
        XCTAssertEqual(render(.bool, [1]), "true")
    }

    // MARK: Network

    func testInetAndCidrMasks() {
        XCTAssertEqual(render(.inet, [2, 8, 0, 4, 10, 0, 0, 1]), "10.0.0.1/8")
        XCTAssertEqual(render(.cidr, [2, 32, 1, 4, 192, 168, 1, 5]), "192.168.1.5/32")
        XCTAssertEqual(render(.cidr, [2, 8, 1, 4, 10, 0, 0, 0]), "10.0.0.0/8")
    }

    func testIPv6Compression() {
        func v6(_ words: [UInt16]) -> String {
            PostgresDriver.ipv6Text(words.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xff)] })
        }
        XCTAssertEqual(v6([0, 0, 0, 0, 0, 0, 0, 1]), "::1")
        XCTAssertEqual(v6([0, 0, 0, 0, 0, 0, 0, 0]), "::")
        XCTAssertEqual(v6([1, 0, 0, 0, 0, 0, 0, 0]), "1::")
        XCTAssertEqual(v6([0x2001, 0xdb8, 0, 0, 1, 0, 0, 1]), "2001:db8::1:0:0:1")
        XCTAssertEqual(v6([0x2001, 0xdb8, 0, 1, 0, 1, 0, 1]), "2001:db8:0:1:0:1:0:1")
        XCTAssertEqual(v6([0, 0, 0, 0, 0, 0xffff, 0x0102, 0x0304]), "::ffff:1.2.3.4")
        XCTAssertEqual(v6([0, 0, 0, 0, 0, 0, 0x0102, 0x0304]), "::1.2.3.4")
    }

    func testMacaddr() {
        XCTAssertEqual(render(.macaddr, [0x08, 0x00, 0x2b, 0x01, 0x02, 0x03]), "08:00:2b:01:02:03")
        XCTAssertEqual(render(.macaddr8, [0x08, 0x00, 0x2b, 0x01, 0x02, 0x03, 0x04, 0x05]),
                       "08:00:2b:01:02:03:04:05")
    }

    // MARK: Scalars

    func testSystemScalars() {
        XCTAssertEqual(render(.regclass, int32(1259)), "1259")
        XCTAssertEqual(render(.oid, [0xff, 0xff, 0xff, 0xff]), "4294967295")
        XCTAssertEqual(render(.pgLSN, [0, 0, 0, 0x16, 0xb3, 0x74, 0xd8, 0x48]), "16/B374D848")
        XCTAssertEqual(render(.tid, int32(3) + [0, 7]), "(3,7)")
        XCTAssertEqual(PostgresDriver.moneyText(cents: 1250), "12.50")
        XCTAssertEqual(PostgresDriver.moneyText(cents: -1), "-0.01")
    }

    func testBits() {
        XCTAssertEqual(render(.varbit, int32(10) + [0b1011_0011, 0b1000_0000]), "1011001110")
        XCTAssertEqual(render(.varbit, int32(0)), "")
        XCTAssertNil(PostgresDriver.bitText(int32(9) + [0xff]))
    }

    func testGeometry() {
        func f8(_ value: Double) -> [UInt8] { withUnsafeBytes(of: value.bitPattern.bigEndian, Array.init) }
        XCTAssertEqual(render(.point, f8(1) + f8(-2.25)), "(1,-2.25)")
        XCTAssertEqual(render(.circle, f8(1) + f8(2) + f8(3)), "<(1,2),3>")
        XCTAssertEqual(render(.path, [0] + int32(2) + f8(0) + f8(0) + f8(1) + f8(1)), "[(0,0),(1,1)]")
        XCTAssertEqual(PostgresDriver.floatText(.infinity), "Infinity")
        XCTAssertEqual(PostgresDriver.floatText(0.1), "0.1")
    }

    // MARK: Ranges, records, text search

    func testRanges() {
        let range = [0x02] + int32(4) + int32(1) + int32(4) + int32(5)
        XCTAssertEqual(render(.int4Range, range), "[1,5)")
        XCTAssertEqual(render(.int4Range, [0x01]), "empty")
        XCTAssertEqual(render(.int8Range, [0x08] + int32(8) + [0, 0, 0, 0, 0, 0, 0, 5]), "(,5)")
        let multi = int32(2) + int32(Int32(range.count)) + range + int32(Int32(range.count)) + range
        XCTAssertEqual(render(.int4multirange, multi), "{[1,5),[1,5)}")
    }

    func testRecord() {
        let record = int32(3) + int32(23) + int32(4) + int32(1)
            + int32(25) + int32(3) + Array("a b".utf8) + int32(25) + int32(-1)
        XCTAssertEqual(render(.record, record), "(1,\"a b\",)")
    }

    func testTsvector() {
        let bytes = int32(2) + Array("cat".utf8) + [0, 0, 1, 0xc0, 0x01]
            + Array("it's".utf8) + [0, 0, 0]
        XCTAssertEqual(render(.tsvector, bytes), "'cat':1A 'it''s'")
    }

    // MARK: Fallback

    func testUnknownTypeFallsBackToTextOrHex() {
        let unknown = PostgresDataType(99_999)
        // Enums and text-like domains send plain UTF-8.
        XCTAssertEqual(render(unknown, Array("sad day".utf8)), "sad day")
        // Anything else becomes hex rather than garbage.
        XCTAssertEqual(render(unknown, [0x00, 0x01, 0xff]), "\\x0001ff")
    }
}
