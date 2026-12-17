import DBKit
import Foundation

/// State of one comparison tab: which two connections, what was read from them, and what
/// of the result is on screen.
@MainActor
@Observable
final class SchemaComparisonModel {
    /// Opens a connection if need be.
    typealias Connect = @MainActor (UUID) async throws -> ConnectionSession

    enum Phase: Equatable {
        case idle
        case reading
        case failed(String)
        case done
    }

    /// A result belongs to the connections it was read from.
    var sourceID: UUID? { didSet { if sourceID != oldValue { reset() } } }
    var targetID: UUID? { didSet { if targetID != oldValue { reset() } } }
    private(set) var phase: Phase = .idle
    private(set) var comparison: SchemaComparison?
    private(set) var scriptError: String?
    var selectedID: String?
    var filter = ""
    /// Leaves out indexes and constraints that differ in name alone.
    var ignoresNames = false {
        didSet { if ignoresNames != oldValue { recompute() } }
    }

    init(sourceID: UUID? = nil, targetID: UUID? = nil) {
        self.sourceID = sourceID
        self.targetID = targetID
    }

    var isReadyToCompare: Bool { sourceID != nil && targetID != nil && sourceID != targetID }

    var visibleObjects: [SchemaComparison.Object] {
        let needle = filter.trimmingCharacters(in: .whitespaces)
        guard let objects = comparison?.objects, !needle.isEmpty else { return comparison?.objects ?? [] }
        return objects.filter { object in
            object.name.name.localizedCaseInsensitiveContains(needle)
                || object.items.contains { $0.name.localizedCaseInsensitiveContains(needle) }
        }
    }

    var selected: SchemaComparison.Object? {
        comparison?.objects.first { $0.id == selectedID }
    }

    private func reset() {
        phase = .idle
        comparison = nil
        scriptError = nil
        selectedID = nil
    }

    func duplicated() -> SchemaComparisonModel {
        let copy = SchemaComparisonModel(sourceID: sourceID, targetID: targetID)
        copy.ignoresNames = ignoresNames
        copy.comparison = comparison
        copy.phase = comparison == nil ? .idle : .done
        copy.selectedID = selectedID
        return copy
    }

    // MARK: Reading

    func compare(connect: @escaping Connect) async {
        guard let sourceID, let targetID, sourceID != targetID else { return }
        phase = .reading
        scriptError = nil
        do {
            async let source = Self.describe(sourceID, connect: connect)
            async let target = Self.describe(targetID, connect: connect)
            let sides = try await (source, target)
            let result = await Self.compute(sides.0, sides.1, ignoringNames: ignoresNames)
            guard self.sourceID == sourceID, self.targetID == targetID else { return }
            show(result)
        } catch {
            guard self.sourceID == sourceID, self.targetID == targetID else { return }
            let isCancelled = error is CancellationError || error as? DatabaseError == .cancelled || Task.isCancelled
            phase = isCancelled ? (comparison == nil ? .idle : .done) : .failed(ConnectionSession.message(for: error))
        }
    }

    private func show(_ result: SchemaComparison) {
        comparison = result
        phase = .done
        if !result.objects.contains(where: { $0.id == selectedID }) { selectedID = firstListed(in: result)?.id }
    }

    /// The topmost object of the list, which goes by kind of change.
    private func firstListed(in result: SchemaComparison) -> SchemaComparison.Object? {
        let order: [SchemaComparison.Change] = [.different, .onlyInSource, .onlyInTarget]
        return order.lazy.compactMap { change in result.objects.first { $0.change == change } }.first
    }

    private static func compute(_ source: SchemaDescription, _ target: SchemaDescription,
                                ignoringNames: Bool) async -> SchemaComparison {
        await Task.detached(priority: .userInitiated) {
            SchemaComparison(source: source, target: target, ignoringNames: ignoringNames)
        }.value
    }

    /// Puts the sides the other way round without reading them again.
    func swap() {
        let previous = comparison
        (sourceID, targetID) = (targetID, sourceID)
        guard let previous else { return }
        show(previous.source, previous.target, reversed: true)
    }

    private func recompute() {
        guard let comparison else { return }
        show(comparison.source, comparison.target, reversed: false)
    }

    private func show(_ source: SchemaDescription, _ target: SchemaDescription, reversed: Bool) {
        show(SchemaComparison(source: reversed ? target : source, target: reversed ? source : target,
                              ignoringNames: ignoresNames))
    }

    private static func describe(_ profileID: UUID, connect: Connect) async throws -> SchemaDescription {
        try await reading(profileID, connect: connect) { try await SchemaReader.describe($0, engine: $1) }
    }

    /// Runs `work` on a session of its own that the server keeps from writing.
    private static func reading<T: Sendable>(
        _ profileID: UUID, connect: Connect,
        _ work: @Sendable (any DatabaseDriver, DatabaseKind) async throws -> T
    ) async throws -> T {
        let session = try await connect(profileID)
        guard let shared = session.driver else { throw DatabaseError.notConnected }
        session.touch()
        do {
            let driver = try await shared.dedicatedSession(readOnly: true)
            do {
                let result = try await work(driver, session.engine)
                await driver.close()
                return result
            } catch {
                await driver.close()
                throw error
            }
        } catch {
            if Task.isCancelled || error as? DatabaseError == .cancelled { throw CancellationError() }
            // Two connections are in play, so the message has to say whose it is.
            throw ConnectionUnavailable(message: "\(session.qualifiedName): \(ConnectionSession.message(for: error))")
        }
    }

    // MARK: Script

    /// The SQL for the given objects, or all of them; nil when it could not be put together.
    func script(objects: Set<String>?, sourceName: String, targetName: String, connect: Connect) async -> String? {
        guard let comparison, let sourceID else { return nil }
        scriptError = nil
        do {
            let tables = SchemaSyncScript.tablesToPrint(for: comparison, objects: objects)
            let statements = tables.isEmpty ? [:] : try await Self.reading(sourceID, connect: connect) {
                try await SchemaReader.createStatements(for: tables, $0, engine: $1)
            }
            return SchemaSyncScript.text(for: comparison, objects: objects, createStatements: statements,
                                         sourceName: sourceName, targetName: targetName)
        } catch {
            if !(error is CancellationError) { scriptError = ConnectionSession.message(for: error) }
            return nil
        }
    }
}
