import Foundation

/// One thing an MCP client asked for, from the moment it asked.
public struct MCPActivity: Identifiable, Equatable, Sendable {
    public enum Refusal: Sendable, Equatable { case declined, busy, timedOut, withdrawn }

    public enum Outcome: Sendable, Equatable {
        case rows(Int, isTruncated: Bool)
        /// Nil when the server doesn't say how many.
        case affected(Int?)
        case file(path: String, rows: Int?)
        case done
        case refused(Refusal)
        case failed(String)
    }

    public enum State: Sendable, Equatable {
        case awaitingApproval
        case running
        case ended(Outcome)
    }

    public let id: UUID
    public let tool: String
    /// The connection as the client calls it.
    public let connection: String
    public let profileID: UUID?
    /// The statement, or what the tool was told to do.
    public let detail: String
    /// Whether `detail` is a statement that can be opened in a console.
    public let isStatement: Bool
    public let isWrite: Bool
    /// The connection lets writes through without asking.
    public let isUnattended: Bool
    public let client: String
    public let requestedAt: Date
    /// Nil while it waits to be allowed, and for good when it wasn't.
    public private(set) var startedAt: Date?
    public private(set) var endedAt: Date?
    public private(set) var state: State

    public init(id: UUID = UUID(), tool: String, connection: String, profileID: UUID? = nil, detail: String,
                isStatement: Bool = false, isWrite: Bool = false, isUnattended: Bool = false,
                needsApproval: Bool = false, client: String, requestedAt: Date) {
        self.id = id
        self.tool = tool
        self.connection = connection
        self.profileID = profileID
        self.detail = detail
        self.isStatement = isStatement
        self.isWrite = isWrite
        self.isUnattended = isUnattended
        self.client = client
        self.requestedAt = requestedAt
        startedAt = needsApproval ? nil : requestedAt
        state = needsApproval ? .awaitingApproval : .running
    }

    public var isActive: Bool {
        if case .ended = state { false } else { true }
    }

    /// How long it ran, without the time spent waiting for an answer.
    public var duration: TimeInterval? {
        guard let startedAt, let endedAt else { return nil }
        return endedAt.timeIntervalSince(startedAt)
    }

    mutating func start(at date: Date) {
        guard state == .awaitingApproval else { return }
        startedAt = date
        state = .running
    }

    mutating func end(_ outcome: Outcome, at date: Date) {
        guard isActive else { return }
        endedAt = date
        state = .ended(outcome)
    }
}

/// What MCP clients asked for, newest first.
public struct MCPActivityLog: Equatable, Sendable {
    public private(set) var entries: [MCPActivity] = []
    private let limit: Int

    public init(limit: Int = 500) { self.limit = limit }

    public mutating func add(_ activity: MCPActivity) {
        entries.insert(activity, at: 0)
        // What is still under way stays, however much came after it.
        while entries.count > limit, let oldest = entries.lastIndex(where: { !$0.isActive }) {
            entries.remove(at: oldest)
        }
    }

    public mutating func start(_ id: UUID, at date: Date) {
        change(id) { $0.start(at: date) }
    }

    public mutating func end(_ id: UUID, _ outcome: MCPActivity.Outcome, at date: Date) {
        change(id) { $0.end(outcome, at: date) }
    }

    private mutating func change(_ id: UUID, _ change: (inout MCPActivity) -> Void) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        change(&entries[index])
    }

    /// Forgets what is over.
    public mutating func clear() { entries.removeAll { !$0.isActive } }

    public var activeCount: Int { entries.count { $0.isActive } }

    /// The one to put in a single line: what waits for the user, then what runs, then
    /// whatever came last.
    public var headline: MCPActivity? {
        entries.first { $0.state == .awaitingApproval } ?? entries.first { $0.isActive } ?? entries.first
    }

    /// Entries with every word of `search` somewhere in them.
    public func entries(matching search: String, writesOnly: Bool = false) -> [MCPActivity] {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard writesOnly || !words.isEmpty else { return entries }
        return entries.filter { entry in
            (!writesOnly || entry.isWrite) && words.allSatisfy { word in
                [entry.detail, entry.connection, entry.tool, entry.client].contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
    }
}
