import XCTest
import DBKit
import NIOSSL
@testable import DBDriverMySQL

final class MySQLTLSTests: XCTestCase {

    func testTLSModesFollowLibpqSemantics() {
        XCTAssertNil(MySQLDriver.makeTLS(.disable))
        XCTAssertEqual(MySQLDriver.makeTLS(.prefer)?.certificateVerification, CertificateVerification.none)
        XCTAssertEqual(MySQLDriver.makeTLS(.require)?.certificateVerification, CertificateVerification.none)
        XCTAssertEqual(MySQLDriver.makeTLS(.verifyCA)?.certificateVerification, .noHostnameVerification)
        XCTAssertEqual(MySQLDriver.makeTLS(.verifyFull)?.certificateVerification, .fullVerification)
    }
}
