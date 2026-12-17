import DBKit
import Foundation

enum ComparisonSide { case source, target }

/// State of one comparison tab: which two connections, what was read from them, what of
/// the result is on screen. Comparing takes neither side's part: the source is merely the
/// one on the left. Which of them should change is asked only when a script is wanted.
@MainActor
@Observable
final class SchemaComparisonModel {
    /// What the model needs to know of the app around it.
    struct Surroundings {
        var connection: @MainActor (UUID) -> ComparedConnection?
        /// Opens a connection if need be.
        var connect: @MainActor (UUID) async throws -> ConnectionSession
    }

    enum Phase: Equatable { case idle, reading, failed, done }

    enum SideState: Equatable {
        case waiting, connecting, reading
        /// How many objects there are.
        case loaded(Int)
        case failed(String)

        var failure: String? { if case .failed(let message) = self { message } else { nil } }
    }

    @ObservationIgnored var surroundings: Surroundings?

    /// A result belongs to the connections it was read from.
    var sourceID: UUID? { didSet { if sourceID != oldValue, !isSwapping { reset() } } }
    var targetID: UUID? { didSet { if targetID != oldValue, !isSwapping { reset() } } }
    @ObservationIgnored private var isSwapping = false
    private(set) var phase: Phase = .idle
    private(set) var sourceState: SideState = .waiting
    private(set) var targetState: SideState = .waiting
    private(set) var comparison: SchemaComparison?
    var selectedID: String?
    var filter = ""
    /// Leaves out indexes and constraints that differ in name alone.
    var ignoresNames = false {
        didSet { if ignoresNames != oldValue { recompute() } }
    }

    /// What a comparison that failed did manage to read, so that trying again needn't.
    @ObservationIgnored private var descriptions: [UUID: SchemaDescription] = [:]

    init(sourceID: UUID? = nil, targetID: UUID? = nil) {
        self.sourceID = sourceID
        self.targetID = targetID
    }

    var isReadyToCompare: Bool { sourceID != nil && targetID != nil && sourceID != targetID }

    var source: ComparedConnection? { sourceID.flatMap { surroundings?.connection($0) } }
    var target: ComparedConnection? { targetID.flatMap { surroundings?.connection($0) } }

    var titles: ComparedSides.Titles? {
        guard let source, let target else { return nil }
        return ComparedSides.titles(source, target)
    }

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
        (sourceState, targetState) = (.waiting, .waiting)
        comparison = nil
        selectedID = nil
        excluded = []
        changing = nil
        descriptions = [:]
    }

    /// Puts the left side on the right and the other way round. What was read stays good.
    func swapSides() {
        guard phase != .reading, changing == nil, targetID != nil else { return }
        isSwapping = true
        (sourceID, targetID) = (targetID, sourceID)
        isSwapping = false
        (sourceState, targetState) = (targetState, sourceState)
        comparison = comparison?.reversed()
    }

    func duplicated() -> SchemaComparisonModel {
        let copy = SchemaComparisonModel(sourceID: sourceID, targetID: targetID)
        copy.surroundings = surroundings
        copy.ignoresNames = ignoresNames
        copy.comparison = comparison
        copy.phase = comparison == nil ? .idle : .done
        if comparison != nil { (copy.sourceState, copy.targetState) = (sourceState, targetState) }
        copy.selectedID = selectedID
        copy.excluded = excluded
        copy.changing = changing
        return copy
    }

    // MARK: Reading

    func compare() async {
        guard let sourceID, let targetID, sourceID != targetID else { return }
        let known = phase == .failed ? descriptions : [:]
        phase = .reading
        async let first = describe(sourceID, known: known[sourceID])
        async let second = describe(targetID, known: known[targetID])
        let sides = await (first, second)
        guard Set([self.sourceID, self.targetID]) == [sourceID, targetID] else { return }
        descriptions = [:]
        switch sides {
        case (.success(let source), .success(let target)):
            let ignoresNames = ignoresNames
            let result = await Task.detached(priority: .userInitiated) {
                SchemaComparison(source: source, target: target, ignoringNames: ignoresNames)
            }.value
            guard self.sourceID == sourceID, self.targetID == targetID else { return }
            createStatements = [:]
            show(result)
        case (let source, let target):
            func isCancelled(_ side: Result<SchemaDescription, any Error>) -> Bool {
                if case .failure(let error) = side { error is CancellationError } else { false }
            }
            if Task.isCancelled || isCancelled(source) || isCancelled(target) {
                phase = comparison == nil ? .idle : .done
                let counts = comparison.map { (Self.count($0.source), Self.count($0.target)) }
                sourceState = counts.map { .loaded($0.0) } ?? .waiting
                targetState = counts.map { .loaded($0.1) } ?? .waiting
                return
            }
            descriptions[sourceID] = try? source.get()
            descriptions[targetID] = try? target.get()
            comparison = nil
            phase = .failed
            changing = nil
        }
    }

    private static func count(_ side: SchemaDescription) -> Int {
        side.tables.count + side.enums.count + side.sequences.count
    }

    private func show(_ result: SchemaComparison) {
        comparison = result
        phase = .done
        (sourceState, targetState) = (.loaded(Self.count(result.source)), .loaded(Self.count(result.target)))
        if !result.objects.contains(where: { $0.id == selectedID }) { selectedID = firstListed(in: result)?.id }
        if result.objects.isEmpty { changing = nil }
        refreshScript()
    }

    /// The topmost object of the list, which goes by kind of change.
    private func firstListed(in result: SchemaComparison) -> SchemaComparison.Object? {
        let order: [SchemaComparison.Change] = [.different, .onlyInSource, .onlyInTarget]
        return order.lazy.compactMap { change in result.objects.first { $0.change == change } }.first
    }

    private func recompute() {
        guard let comparison else { return }
        show(SchemaComparison(source: comparison.source, target: comparison.target, ignoringNames: ignoresNames))
    }

    private func set(_ state: SideState, of id: UUID) {
        if id == sourceID { sourceState = state } else if id == targetID { targetState = state }
    }

    private func describe(_ id: UUID, known: SchemaDescription?) async -> Result<SchemaDescription, any Error> {
        if let known { return .success(known) }
        set(.connecting, of: id)
        do {
            let description = try await reading(id) { try await SchemaReader.describe($0, engine: $1) }
            set(.loaded(Self.count(description)), of: id)
            return .success(description)
        } catch {
            if !(error is CancellationError) { set(.failed(ConnectionSession.message(for: error)), of: id) }
            return .failure(error)
        }
    }

    /// Runs `work` on a session of its own that the server keeps from writing.
    private func reading<T: Sendable>(
        _ id: UUID, _ work: @Sendable (any DatabaseDriver, DatabaseKind) async throws -> T
    ) async throws -> T {
        guard let surroundings else { throw DatabaseError.notConnected }
        do {
            let session = try await surroundings.connect(id)
            guard let shared = session.driver else { throw DatabaseError.notConnected }
            session.touch()
            if phase == .reading { set(.reading, of: id) }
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
            throw error
        }
    }

    // MARK: Choosing objects

    /// Objects left out of the script. Kept rather than the chosen ones, so that what a
    /// repeated comparison finds anew is in.
    private(set) var excluded: Set<String> = []

    var includedCount: Int { comparison?.objects.count { !excluded.contains($0.id) } ?? 0 }

    func isIncluded(_ id: String) -> Bool { !excluded.contains(id) }

    func include(_ ids: some Sequence<String>, _ isIncluded: Bool) {
        if isIncluded { excluded.subtract(ids) } else { excluded.formUnion(ids) }
        refreshScript()
    }

    // MARK: Script

    /// The side a script should change; nil while the two are only being compared.
    var changing: ComparisonSide? {
        didSet {
            guard changing != oldValue else { return }
            createStatements = [:]
            refreshScript()
        }
    }

    var changedID: UUID? { changing.flatMap { $0 == .source ? sourceID : targetID } }
    var changed: ComparedConnection? { changing.flatMap { $0 == .source ? source : target } }

    /// The names of both sides by the part they play in the script.
    var direction: (model: String, changed: String)? {
        guard let changing, let titles else { return nil }
        return changing == .source ? (titles.second, titles.first) : (titles.first, titles.second)
    }

    /// Starts on a script that changes `side`, which is what is shown first.
    func prepareScript(changing side: ComparisonSide) {
        guard comparison != nil else { return }
        changing = side
        showScript()
    }

    /// Has the script change the other side instead. Both stay where they are.
    func turnScript() {
        guard let changing else { return }
        self.changing = changing == .source ? .target : .source
    }

    func showScript() {
        // So that picking any object, the last one too, gets back to the differences.
        selectedID = nil
        isPreviewing = true
    }

    /// Back to looking at both sides alike.
    func leaveScript() {
        changing = nil
        isPreviewing = false
        if selectedID == nil, let comparison { selectedID = firstListed(in: comparison)?.id }
    }

    /// The script for the chosen objects; nil with nothing to compare.
    private(set) var script: SchemaSyncScript.Script?
    /// Whether `script` still belongs to an earlier choice.
    private(set) var isWriting = false
    private(set) var scriptError: String?
    var isPreviewing = false {
        didSet { if isPreviewing != oldValue { refreshScript() } }
    }
    /// The user has said they know which database the script changes. Goes for this one
    /// script only.
    var isAcknowledged = false

    /// The comparison with the changed side as the target, which is how a script wants it.
    private var directed: SchemaComparison?
    /// MySQL: the model's own wording of its tables, read once a script needs it.
    private var createStatements: [String: String] = [:]
    @ObservationIgnored private var scriptTask: Task<Void, Never>?

    private var included: Set<String> {
        Set(comparison?.objects.map(\.id) ?? []).subtracting(excluded)
    }

    private var missingStatements: [String] {
        guard let directed else { return [] }
        return SchemaSyncScript.tablesToPrint(for: directed, objects: included).filter { createStatements[$0] == nil }
    }

    /// Nil while the definitions MySQL has to print are missing.
    var statementCount: Int? { missingStatements.isEmpty ? script?.statementCount : nil }

    /// What the script does about each item of `object`, by the item's id. Empty while
    /// nothing is to change.
    func effects(on object: SchemaComparison.Object) -> [String: SchemaSyncScript.Effect] {
        guard let directed, let same = directed.objects.first(where: { $0.id == object.id }) else { return [:] }
        let effects = SchemaSyncScript.effects(on: same, in: directed, createStatements: createStatements)
        let pairs = zip(object.items, same.items).compactMap { item, same in effects[same.id].map { (item.id, $0) } }
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }

    /// What has to go before `object` can be dropped.
    func dependents(of object: SchemaComparison.Object) -> [SchemaDescription.ObjectName] {
        directed?.dependents(of: object) ?? []
    }

    /// Whether only the side that changes has `object`, or only the model. Nil while
    /// nothing is to change, and for what both have.
    func isExtra(_ object: SchemaComparison.Object) -> Bool? {
        guard let changing, object.change != .different else { return nil }
        return (object.change == .onlyInSource) == (changing == .source)
    }

    /// Whether `object` is for the user to create, as the script can't.
    func isCreatedByHand(_ object: SchemaComparison.Object) -> Bool {
        guard let directed, let same = directed.objects.first(where: { $0.id == object.id }) else { return false }
        return SchemaSyncScript.isCreatedByHand(same, in: directed, createStatements: createStatements)
    }

    private func refreshScript() {
        scriptTask?.cancel()
        isAcknowledged = false
        scriptError = nil
        guard let changing, let comparison, let direction, let modelID = changing == .source ? targetID : sourceID else {
            directed = nil
            script = nil
            isWriting = false
            return
        }
        isWriting = true
        let directed = changing == .source ? comparison.reversed() : comparison
        self.directed = directed
        let included = included
        let missing = isPreviewing ? missingStatements : []
        scriptTask = Task {
            do {
                if !missing.isEmpty {
                    let read = try await reading(modelID) {
                        try await SchemaReader.createStatements(for: missing, $0, engine: $1)
                    }
                    try Task.checkCancellation()
                    createStatements.merge(read) { $1 }
                }
                let statements = createStatements
                let script = await Task.detached(priority: .userInitiated) {
                    SchemaSyncScript.script(for: directed, objects: included, createStatements: statements,
                                            sourceName: direction.model, targetName: direction.changed)
                }.value
                try Task.checkCancellation()
                self.script = script
                isWriting = false
            } catch {
                guard !Task.isCancelled else { return }
                // A script with holes in it is worse than none.
                script = nil
                isWriting = false
                if !(error is CancellationError) { scriptError = ConnectionSession.message(for: error) }
            }
        }
    }
}
