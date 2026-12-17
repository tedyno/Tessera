import XCTest
import DBKit

final class MCPActivityTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func activity(_ detail: String = "SELECT 1", connection: String = "shop", isWrite: Bool = false,
                          needsApproval: Bool = false) -> MCPActivity {
        MCPActivity(tool: "run_query", connection: connection, detail: detail, isStatement: true, isWrite: isWrite,
                    needsApproval: needsApproval, client: "client 1", requestedAt: start)
    }

    func testAQueryIsThereWhileItRuns() {
        var log = MCPActivityLog()
        let query = activity()
        log.add(query)
        XCTAssertEqual(log.entries.map(\.state), [.running])
        XCTAssertEqual(log.activeCount, 1)
        XCTAssertNil(log.entries[0].duration)
        log.end(query.id, .rows(3, isTruncated: false), at: start + 2)
        XCTAssertEqual(log.entries.map(\.state), [.ended(.rows(3, isTruncated: false))])
        XCTAssertEqual(log.entries[0].duration, 2)
        XCTAssertEqual(log.activeCount, 0)
    }

    func testWaitingForAnAnswerIsNotRunning() {
        var log = MCPActivityLog()
        let write = activity(isWrite: true, needsApproval: true), refused = activity(isWrite: true, needsApproval: true)
        log.add(write)
        log.add(refused)
        XCTAssertEqual(log.entries.map(\.state), [.awaitingApproval, .awaitingApproval])
        log.start(write.id, at: start + 30)
        log.end(write.id, .affected(1), at: start + 31)
        log.end(refused.id, .refused(.declined), at: start + 40)
        XCTAssertEqual(log.entries.map(\.duration), [nil, 1])
    }

    func testTheFirstOutcomeStands() {
        var log = MCPActivityLog()
        let query = activity()
        log.add(query)
        log.end(query.id, .failed("no"), at: start)
        log.end(query.id, .done, at: start + 1)
        log.start(query.id, at: start + 1)
        XCTAssertEqual(log.entries.map(\.state), [.ended(.failed("no"))])
    }

    func testTheLimitAndClearingSpareWhatIsUnderWay() {
        var log = MCPActivityLog(limit: 2)
        let long = activity("long")
        log.add(long)
        for index in 0..<4 {
            let query = activity("\(index)")
            log.add(query)
            log.end(query.id, .done, at: start)
        }
        XCTAssertEqual(log.entries.map(\.detail), ["3", "long"])
        log.clear()
        XCTAssertEqual(log.entries.map(\.detail), ["long"])
    }

    func testHeadlinePutsTheUsersTurnFirst() {
        var log = MCPActivityLog()
        XCTAssertNil(log.headline)
        let done = activity("done"), running = activity("running"), waiting = activity("waiting", needsApproval: true)
        for entry in [waiting, running, done] { log.add(entry) }
        log.end(done.id, .done, at: start)
        XCTAssertEqual(log.headline?.detail, "waiting")
        log.end(waiting.id, .refused(.timedOut), at: start)
        XCTAssertEqual(log.headline?.detail, "running")
        log.end(running.id, .done, at: start)
        XCTAssertEqual(log.headline?.detail, "done")
    }

    func testSearch() {
        var log = MCPActivityLog()
        log.add(activity("SELECT * FROM orders", connection: "shop"))
        log.add(activity("DELETE FROM orders", connection: "logs", isWrite: true))
        XCTAssertEqual(log.entries(matching: " ").count, 2)
        XCTAssertEqual(log.entries(matching: "ORDERS shop").map(\.connection), ["shop"])
        XCTAssertEqual(log.entries(matching: "", writesOnly: true).map(\.connection), ["logs"])
        XCTAssertEqual(log.entries(matching: "shop", writesOnly: true), [])
    }
}
