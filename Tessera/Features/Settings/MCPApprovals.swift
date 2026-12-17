import SwiftUI
import AppKit
import DBKit

/// Blocks an MCP request until the user approves it in the app. A request that is
/// never answered times out rather than pinning the connection open forever.
@MainActor
@Observable
final class MCPApprovals {
    /// What a request asks for. Allowing writes for a while covers exports as well,
    /// never the other way round.
    enum Kind { case export, write }

    struct Request: Identifiable, Equatable {
        let id = UUID()
        let kind: Kind
        let profileID: UUID
        let title: String
        /// The exact SQL or file involved — shown verbatim so nothing is hidden.
        let detail: String
    }

    /// Why a request finished the way it did — a prompt the user never saw must not
    /// be reported to the client as a refusal.
    enum Outcome {
        case approved
        case declined
        /// Another approval was already on screen; this one was never shown.
        case busy
        case timedOut
        /// The client hung up before anyone answered.
        case withdrawn

        var isApproved: Bool { self == .approved }

        /// How the activity log puts it, nil for a yes.
        var refusal: MCPActivity.Refusal? {
            switch self {
            case .approved: nil
            case .declined: .declined
            case .busy: .busy
            case .timedOut: .timedOut
            case .withdrawn: .withdrawn
            }
        }

        /// Explanation for the MCP client, which should retry on `.busy`.
        func message(_ action: String) -> String {
            switch self {
            case .approved: "Approved."
            case .declined: "The user declined the \(action)."
            case .busy: "Another approval is already on screen — retry the \(action) shortly."
            case .withdrawn: "The \(action) was withdrawn."
            case .timedOut: "The \(action) prompt timed out without an answer."
            }
        }
    }

    private struct Waiter {
        let request: Request
        let continuation: CheckedContinuation<Outcome, Never>
    }

    /// FIFO of requests; the first one is the prompt currently on screen. Queuing
    /// means a second write during an open prompt waits its turn instead of failing.
    @ObservationIgnored private var waiters: [Waiter] = []
    /// Bumped whenever the queue changes, so `pending` re-reads under Observation.
    private var queueVersion = 0

    /// The prompt currently on screen, if any.
    var pending: Request? {
        _ = queueVersion
        return waiters.first?.request
    }

    /// How many requests are waiting behind the current one.
    var queuedCount: Int {
        _ = queueVersion
        return max(waiters.count - 1, 0)
    }

    /// Per-connection "allow without asking" windows the user granted explicitly.
    private var autoApproved: [UUID: (kind: Kind, until: Date)] = [:]

    /// Seconds before an unanswered prompt is treated as a refusal.
    static let timeout: Duration = .seconds(60)
    /// How long "Allow for a while" suppresses further prompts on that connection.
    static let autoApproveWindow: TimeInterval = 5 * 60

    func isAutoApproved(_ kind: Kind, _ profileID: UUID) -> Bool {
        guard let window = autoApproved[profileID] else { return false }
        guard window.until > Date() else {
            autoApproved[profileID] = nil
            return false
        }
        return window.kind == .write || kind == .export
    }

    /// Shows the prompt (queuing behind any open one) and waits for the user or a
    /// timeout. Returns immediately when the connection is inside an auto-approve
    /// window the user granted.
    func request(_ kind: Kind, title: String, profileID: UUID, detail: String) async -> Outcome {
        guard !Task.isCancelled else { return .withdrawn }
        if isAutoApproved(kind, profileID) { return .approved }
        let request = Request(kind: kind, profileID: profileID, title: title, detail: detail)
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiters.append(Waiter(request: request, continuation: continuation))
                queueVersion &+= 1
                if waiters.count == 1 { present(request) }
            }
        } onCancel: {
            Task { @MainActor in self.withdraw(request.id) }
        }
        // Answered in the moment the client hung up.
        return Task.isCancelled ? .withdrawn : outcome
    }

    private func withdraw(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.request.id == id }) else { return }
        guard index > 0 else { return resolve(.withdrawn) }
        let waiter = waiters.remove(at: index)
        queueVersion &+= 1
        waiter.continuation.resume(returning: .withdrawn)
    }

    /// Brings the app forward for the front request and arms its timeout.
    private func present(_ request: Request) {
        // The request comes from a background client, so the app is usually not
        // frontmost — bring it forward (and bounce the Dock icon) so the prompt
        // isn't left unanswered behind other windows until it times out.
        NSApp.activate()
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        NSApp.requestUserAttention(.criticalRequest)
        Task { [weak self] in
            try? await Task.sleep(for: Self.timeout)
            guard let self, self.waiters.first?.request.id == request.id else { return }
            self.resolve(.timedOut)
        }
    }

    func approve() { resolve(.approved) }
    func decline() { resolve(.declined) }

    /// Approves this request and stops asking for that connection for a few minutes.
    func approveForAWhile() {
        if let request = waiters.first?.request {
            autoApproved[request.profileID] = (request.kind, Date().addingTimeInterval(Self.autoApproveWindow))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.autoApproveWindow))
                self?.autoApproved = self?.autoApproved.filter { $0.value.until > Date() } ?? [:]
            }
        }
        resolve(.approved)
    }

    /// Whether some connection is let through for now without asking.
    var isLettingThrough: Bool { !autoApproved.isEmpty }

    /// Asks about everything again, the way out of "Allow for 5 min".
    func revokeAutoApprovals() { autoApproved.removeAll() }

    private func resolve(_ outcome: Outcome) {
        guard !waiters.isEmpty else { return }   // already answered
        let waiter = waiters.removeFirst()
        queueVersion &+= 1
        waiter.continuation.resume(returning: outcome)
        // Auto-approve may have been granted meanwhile; drain those without prompting.
        while let next = waiters.first, isAutoApproved(next.request.kind, next.request.profileID) {
            waiters.removeFirst()
            queueVersion &+= 1
            next.continuation.resume(returning: .approved)
        }
        if let next = waiters.first { present(next.request) }
    }
}

/// A rolling record of what MCP does, so the server is never a black box. In memory only:
/// statements can hold anything, and nobody asked for them to be kept.
@MainActor
@Observable
final class MCPAuditLog {
    private(set) var log = MCPActivityLog()

    /// Name of the connected client, stamped onto every entry.
    var client = String(localized: "An MCP client")

    /// Enters a request before it is carried out, so it can be seen while it runs.
    func begin(tool: String, connection: String, profileID: UUID?, detail: String, isStatement: Bool = false,
               isWrite: Bool = false, isUnattended: Bool = false, needsApproval: Bool = false) -> UUID {
        let activity = MCPActivity(tool: tool, connection: connection, profileID: profileID, detail: detail,
                                   isStatement: isStatement, isWrite: isWrite, isUnattended: isUnattended,
                                   needsApproval: needsApproval, client: client, requestedAt: Date())
        log.add(activity)
        return activity.id
    }

    /// The user said yes.
    func start(_ id: UUID) { log.start(id, at: Date()) }

    func end(_ id: UUID, _ outcome: MCPActivity.Outcome) { log.end(id, outcome, at: Date()) }

    func clear() { log.clear() }
}
