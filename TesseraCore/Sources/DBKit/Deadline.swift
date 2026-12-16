import Foundation

/// Thrown when an operation outlives its deadline.
public struct OperationTimeout: Error {
    public init() {}
}

/// Races `work` against a timer and returns whichever finishes first, so a network call
/// that never answers fails cleanly instead of hanging.
///
/// The loser is cancelled but not waited for: the libraries underneath mostly ignore
/// cancellation, and waiting for one would turn the limit into its own, longer one. Work
/// that opens something must therefore close it when it finds itself cancelled.
public func withTimeout<T: Sendable>(
    _ limit: Duration,
    _ work: @escaping @Sendable () async throws -> T
) async throws -> T {
    let race = Race<T>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            race.begin(continuation)
            race.add(Task {
                do { race.finish(.success(try await work())) } catch { race.finish(.failure(error)) }
            })
            race.add(Task {
                guard (try? await Task.sleep(for: limit)) != nil else { return }
                race.finish(.failure(OperationTimeout()))
            })
        }
    } onCancel: {
        race.finish(.failure(CancellationError()))
    }
}

private final class Race<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var result: Result<T, any Error>?
    private var runners: [Task<Void, Never>] = []

    func begin(_ continuation: CheckedContinuation<T, any Error>) {
        let early: Result<T, any Error>? = lock.withLock {
            if result == nil { self.continuation = continuation }
            return result
        }
        if let early { continuation.resume(with: early) }
    }

    func add(_ runner: Task<Void, Never>) {
        let late = lock.withLock {
            if result == nil { runners.append(runner) }
            return result != nil
        }
        if late { runner.cancel() }
    }

    func finish(_ outcome: Result<T, any Error>) {
        let ended: (CheckedContinuation<T, any Error>?, [Task<Void, Never>]) = lock.withLock {
            guard result == nil else { return (nil, []) }
            result = outcome
            defer { continuation = nil; runners = [] }
            return (continuation, runners)
        }
        for runner in ended.1 { runner.cancel() }
        ended.0?.resume(with: outcome)
    }
}
