import XCTest
import DBKit

final class DeadlineTests: XCTestCase {
    func testResultAndError() async throws {
        struct Broken: Error {}
        let value = try await withTimeout(.seconds(5)) { 42 }
        XCTAssertEqual(value, 42)
        do {
            try await withTimeout(.seconds(5)) { throw Broken() }
            XCTFail("expected the error of the work")
        } catch is Broken {}
    }

    /// What a network library does: a callback that arrives when it arrives.
    private static func deaf(_ seconds: Double) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { continuation.resume() }
        }
    }

    func testLimitHoldsForWorkThatIgnoresCancellation() async throws {
        let start = ContinuousClock.now
        do {
            try await withTimeout(.milliseconds(100)) { await Self.deaf(3) }
            XCTFail("expected a timeout")
        } catch is OperationTimeout {}
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func testLateWorkLearnsItWasAbandoned() async throws {
        let told = expectation(description: "cancelled")
        _ = try? await withTimeout(.milliseconds(50)) {
            await Self.deaf(0.3)
            if Task.isCancelled { told.fulfill() }
        }
        await fulfillment(of: [told], timeout: 5)
    }

    func testCancellingTheCaller() async throws {
        let start = ContinuousClock.now
        let task = Task { try await withTimeout(.seconds(60)) { await Self.deaf(3) } }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }
}
