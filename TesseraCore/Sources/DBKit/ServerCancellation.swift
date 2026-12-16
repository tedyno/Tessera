import Foundation

/// Runs `body` and, when the surrounding task is cancelled meanwhile, asks the server
/// through `stop` to end it. Returns only after that request was answered, so it can't
/// arrive late and hit whatever runs on the connection next.
public func withServerCancellation<T: Sendable>(
    isolation: isolated (any Actor)? = #isolation,
    stop: @escaping @Sendable () async -> Void,
    _ body: () async throws -> T
) async throws -> T {
    let request = StopRequest()
    do {
        let value = try await withTaskCancellationHandler(operation: body) { request.send(stop) }
        await request.answered()
        return value
    } catch {
        await request.answered()
        throw error
    }
}

private final class StopRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var isOver = false

    func send(_ stop: @escaping @Sendable () async -> Void) {
        lock.withLock {
            if !isOver { task = Task { await stop() } }
        }
    }

    func answered() async {
        let pending = lock.withLock { isOver = true; return task }
        await pending?.value
    }
}
