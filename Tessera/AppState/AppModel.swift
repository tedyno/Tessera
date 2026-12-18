import SwiftUI
import AppKit
import DBKit
import DBMCPServer
import DBPersistence
import DBTunnel
import UniformTypeIdentifiers

/// Scene-level state so menu-bar commands (keyboard shortcuts) can act on the
/// active window: owns the connections and the query console plus the small bits
/// of UI state the commands toggle.
@MainActor
@Observable
final class AppModel {
    let connections = ConnectionsModel()
    let console = QueryConsoleModel()
    /// Exports, dumps and restores, surfaced together in the status bar.
    let backgroundJobs = BackgroundJobsModel()

    // MARK: MCP

    let mcpApprovals = MCPApprovals()
    let mcpAudit = MCPAuditLog()
    /// Recently deleted connections, so an unattended delete stays undoable.
    let mcpTrash = MCPConnectionTrash()
    @ObservationIgnored private let mcpServer = MCPHTTPServer()
    @ObservationIgnored private lazy var mcpBridge = MCPBridge(app: self)
    private(set) var mcpRunning = false
    private(set) var mcpError: String?
    /// Name/version the connected MCP client reported at `initialize` (Claude Code,
    /// Codex, an editor…). Any client can connect, so this is never assumed.
    var mcpClientName: String?
    /// What to call the client in approval prompts.
    var mcpClientLabel: String { mcpClientName ?? String(localized: "An MCP client") }

    init() {
        // Let a run auto-reconnect a dropped session before executing.
        console.reconnect = { [weak self] session in
            guard let self, let profile = self.connections.profile(id: session.id) else { return }
            await self.openSession(session, profile: profile)
        }
        console.jobs = backgroundJobs
        console.onSchemaLoaded = { [weak self] tree, profileID in self?.cacheSchema(tree, for: profileID) }
        schemaCache = schemaCacheStore.load()
        // Disconnected connections still browse (and diagram) their last
        // introspected schema straight from the persisted cache.
        console.cachedSchemaProvider = { [weak self] profileID in
            self?.schemaCache[profileID]?.tree
        }

        // The schema tree follows whichever connection is in focus, and focus moves
        // on tab/pane activation too — not just on an organizer click. Without
        // mirroring it back into the highlight the two drift apart, and then
        // clicking the highlighted row changes no value at all, so `.onChange`
        // never fires and the tree stays on the other connection.
        console.onFocusSession = { [weak self] session in
            guard let self else { return }
            if let selection {
                // A highlighted folder means the user is organizing, not browsing —
                // the highlight only ever moves off another connection.
                guard let highlighted = connections.profileID(forNode: selection) else { return }
                guard highlighted != session.id else { return }
            }
            guard let nodeID = connections.firstNodeID(forProfile: session.id) else { return }
            selection = nodeID
        }

        // Recoloring or renaming a connection must show up in the open tabs'
        // chips and the status bar immediately, not on the next reconnect.
        connections.onProfileChanged = { [weak self] profile in
            guard let self else { return }
            // Also when it isn't open: its name can now be, or no longer be, another's.
            syncPlaces()
            guard let session = console.session(for: profile.id) else { return }
            session.name = profile.name
            session.colorName = profile.color
        }
        connections.onOrganizerChanged = { [weak self] in self?.syncPlaces() }

        // A live session would go on talking to the old server under the new one's name.
        connections.onTargetChanged = { [weak self] profile in
            guard let self, let session = self.console.session(for: profile.id) else { return }
            session.preferredDatabase = nil
            Task { await session.close(reason: "Connection settings changed") }
        }

        // Deleting a connection must take its live session and tabs with it.
        connections.onProfilesRemoved = { [weak self] profileIDs in
            guard let self else { return }
            for profileID in profileIDs {
                self.console.forgetSession(profileID: profileID)
                self.discardCachedSchema(for: profileID)
            }
            // Filter and persist the history once for the whole batch, not once per
            // profile — deleting many connections shouldn't re-encode it N times.
            self.console.clearHistory(profileIDs: profileIDs)
        }
        NotificationCenter.default.addObserver(forName: .mcpSettingsChanged, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncMCPServer() }
        }
        startIdleDisconnectSweep()

        // The workspace survives a relaunch: tabs are saved on quit — and every few
        // seconds, so a crash or a power cut doesn't take an unsaved script with it —
        // and recreated (without running anything) on the next start.
        restoreOpenTabs()
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }
                self.saveOpenTabs()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.saveOpenTabs()
                self?.connections.flushWrites()
                self?.console.flushWrites()
            }
        }
        // Keychain housekeeping waits until the app is frontmost: reading the vault
        // prompts on a freshly-signed build, and doing it mid-launch would pop the
        // dialog before the app activates, leaving it stuck in the background.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.didPurgeOrphans else { return }
                self.didPurgeOrphans = true
                self.connections.purgeOrphanSecrets()
            }
        }
    }

    /// One-shot guard so the orphan purge runs on the first activation only.
    @ObservationIgnored private var didPurgeOrphans = false

    /// Brings the MCP server in line with the setting: running when enabled, stopped
    /// otherwise. Safe to call repeatedly.
    func syncMCPServer() {
        Task { await applyMCPSetting() }
    }

    private func applyMCPSetting(attempt: Int = 0) async {
        guard MCPSettings.isEnabled else {
            await mcpServer.stop()
            mcpRunning = false
            mcpError = nil
            return
        }
        let service = MCPService(source: mcpBridge)
        do {
            try await mcpServer.start(port: MCPSettings.port, token: MCPSettings.token) { data in
                await service.handle(data)
            }
            mcpRunning = true
            mcpError = nil
        } catch is CancellationError {
            // A newer setting took over.
        } catch {
            mcpRunning = false
            mcpError = String(localized: "Could not listen on port \(String(MCPSettings.port)): \(error.localizedDescription)")
            // A relaunch can lose the race for the port against its own dying
            // predecessor — retry briefly before giving up until a settings change.
            guard attempt < 5 else { return }
            try? await Task.sleep(for: .seconds(2))
            guard MCPSettings.isEnabled, !mcpRunning else { return }
            await applyMCPSetting(attempt: attempt + 1)
        }
    }

    /// Connects a profile if needed and returns its live session.
    func ensureSessionReady(profileID: UUID) async -> ConnectionSession? {
        guard let profile = connections.profile(id: profileID) else { return nil }
        let session = ensureSession(profile: profile)
        if !session.isReady { await openSession(session, profile: profile) }
        return session.isReady ? session : nil
    }

    /// See `present(_:_:)`: the MCP paths need the live tunnel just the same.
    private func openTunnelIfNeeded(for profile: ConnectionProfile) async throws {
        guard profile.ssh != nil else { return }
        guard await ensureSessionReady(profileID: profile.id) != nil else {
            throw MCPToolError("Could not open the SSH tunnel for “\(profile.name)”.")
        }
    }

    /// Export driven by MCP: destination is ours, never the caller's.
    func runMCPExport(profile: ConnectionProfile, schemas: [String], tables: [String],
                      structure: Bool, data: Bool, gzip: Bool) async throws -> MCPExportResult {
        guard structure || data else { throw MCPToolError("Nothing to export: both structure and data are off.") }
        try await openTunnelIfNeeded(for: profile)
        let target = ExportTarget(profileID: profile.id, schemas: schemas, tables: tables)
        guard let context = try await exportContext(for: target) else {
            throw MCPToolError("Could not resolve connection details.")
        }
        let serverMajor = context.serverVersion.flatMap(DumpTool.majorVersion)
        guard let binary = await dumpRunner.locateBest(kind: context.kind, serverMajor: serverMajor,
                                                        override: UserDefaults.standard.string(
                                                            forKey: "tessera.dumpPath.\(context.kind.rawValue)")) else {
            throw MCPToolError("\(DumpTool.binaryName(for: context.kind)) is not installed.")
        }
        let base = tables.first ?? schemas.first ?? context.database
        let url = ExportSettings.directory.appendingPathComponent(
            ExportSettings.fileName(base: base, extension: gzip ? "sql.gz" : "sql"))
        let (outcome, missing) = await dumpRunner.dumpWithRoutinesIfAllowed(
            engine: context.kind, binaryPath: binary, connection: context.connection(),
            options: DumpOptions(schemas: schemas, tables: tables, includeStructure: structure,
                                 includeData: data, gzip: gzip, includeRoutines: true), to: url)
        let note = missing.map { "Stored routines and events are not included: \($0.message)" }
        if case .failed(let failure) = outcome { throw MCPToolError(failure.message) }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        return MCPExportResult(path: url.path, bytes: size, note: note)
    }

    /// Import driven by MCP, after approval.
    func runMCPImport(profile: ConnectionProfile, filePath: String) async throws -> MCPImportResult {
        try await openTunnelIfNeeded(for: profile)
        guard let context = try await exportContext(for: ExportTarget(profileID: profile.id)) else {
            throw MCPToolError("Could not resolve connection details.")
        }
        let url = URL(fileURLWithPath: filePath)
        let input = RestoreInput.detect(file: url)
        let binaryName = RestoreTool.binaryName(for: context.kind, input: input)
        guard let binary = await dumpRunner.locateBest(
            named: binaryName, engine: context.kind,
            serverMajor: context.serverVersion.flatMap(DumpTool.majorVersion),
            override: UserDefaults.standard.string(
                forKey: "tessera.restorePath.\(context.kind.rawValue).\(binaryName)")) else {
            throw MCPToolError("\(binaryName) is not installed.")
        }
        let outcome = await dumpRunner.restore(engine: context.kind, binaryPath: binary,
                                               connection: context.connection(), input: input,
                                               from: url, options: RestoreOptions())
        if case .failed(let failure) = outcome { throw MCPToolError(failure.message) }
        if let session = console.session(for: profile.id) { await session.refreshSchema() }
        return MCPImportResult(file: filePath, message: "Imported \(url.lastPathComponent)")
    }

    var selection: UUID?
    var columnVisibility: NavigationSplitViewVisibility = .all
    var showingNewConnection = false
    var newConnectionParent: UUID?
    var showingEditConnection = false
    var editingProfile: ConnectionProfile?
    @ObservationIgnored var editingSecrets = Secrets()
    var showingHistory = false
    /// The ⌘K command palette.
    var showingCommandPalette = false
    /// Bumped to request first-responder focus in the SQL editor (⌘L).
    var editorFocusRequests = 0

    /// Set when a run needs the user to choose subselect vs. whole statement.
    var pendingRun: RunChoice?
    @ObservationIgnored private var pendingRunTab: QueryTab?
    var showingRunChoice = false

    /// A multi-statement selection waiting for the user to confirm it.
    struct PendingBatch {
        let steps: [SQLBatchStep]
        /// Safety warnings across the whole selection (DELETE without WHERE, …).
        let warnings: [SQLSafety.Warning]
        /// Some statement writes to a connection marked read-only.
        let writesToReadOnly: Bool
        let tab: QueryTab
    }
    var pendingBatch: PendingBatch?
    var showingBatchConfirm = false

    /// Confirmation before writing to a read-only connection.
    var showingReadOnlyConfirm = false

    /// Confirmation before running a destructive statement (DROP / TRUNCATE /
    /// DELETE or UPDATE without WHERE).
    var showingDestructiveConfirm = false
    /// What the destructive confirmation warns about.
    private(set) var destructiveSummary = ""
    /// The write one of the two confirmations above is about, on the tab it was started
    /// from — the active one may be another by the time the user answers.
    @ObservationIgnored private var pendingWrite: (tab: QueryTab, start: () -> Void)?

    /// Starts `start`, asking first when it is destructive or writes to a connection
    /// marked read-only.
    private func confirming(_ tab: QueryTab, warnings: [SQLSafety.Warning], writes: Bool,
                            _ start: @escaping () -> Void) {
        let isReadOnly = writes && isReadOnly(tab)
        guard !warnings.isEmpty || isReadOnly else { return start() }
        pendingWrite = (tab, start)
        guard !warnings.isEmpty else {
            showingReadOnlyConfirm = true
            return
        }
        var lines: [String] = []
        for text in warnings.map(\.risk.explanation) where !lines.contains(text) { lines.append(text) }
        if isReadOnly { lines.append(String(localized: "You marked this connection read-only.")) }
        destructiveSummary = lines.joined(separator: "\n")
        showingDestructiveConfirm = true
    }

    func confirmWrite() {
        guard let pending = pendingWrite else { return }
        pendingWrite = nil
        pending.start()
    }

    func cancelWrite() {
        // A cancelled ⇧⌘E leaves no run behind to consume the expectation.
        pendingWrite?.tab.expectedPlan = nil
        pendingWrite = nil
    }

    /// Runs `sql` on the active tab, asking first when it looks destructive.
    /// `checking` lets a caller vet a different string than the one that runs —
    /// EXPLAIN ANALYZE executes the inner statement, but the safety patterns are
    /// start-anchored and would never match once the prefix is glued on.
    /// A run waiting for its `:name` parameter values (the sheet is up).
    struct PendingParameterRun: Identifiable {
        let id = UUID()
        var sql: String
        var checkSQL: String?
        var names: [String]
        var tab: QueryTab
        /// Set when the prompt interrupted a multi-statement selection run: the
        /// values are substituted into every step, not just `sql`.
        var steps: [SQLBatchStep]?
    }
    var pendingParameterRun: PendingParameterRun?
    /// Last values by parameter name, pre-filled on the next prompt.
    var lastParameterValues: [String: String] = [:]

    /// Substitutes the collected values and sends the run on its way.
    func runPendingParameters(_ values: [String: String]) {
        guard let pending = pendingParameterRun else { return }
        pendingParameterRun = nil
        lastParameterValues.merge(values) { _, new in new }
        let pipeline = console.pipeline(for: pending.tab)
        if let steps = pending.steps {
            let filled = steps.map {
                SQLBatchStep(number: $0.number,
                             sql: pipeline.substituteParameters(in: $0.sql, values: values))
            }
            startBatch(filled, on: pending.tab)
            return
        }
        let sql = pipeline.substituteParameters(in: pending.sql, values: values)
        let checkSQL = pending.checkSQL.map {
            pipeline.substituteParameters(in: $0, values: values)
        }
        // A plan is recognized by the statement that asked for it.
        if pending.tab.expectedPlan?.sql == pending.sql { pending.tab.expectedPlan?.sql = sql }
        runChecked(sql, checking: checkSQL, on: pending.tab)
    }

    private func runChecked(_ sql: String, checking checkSQL: String? = nil, on tab: QueryTab) {
        let pipeline = console.pipeline(for: tab)
        // Placeholders (`:name` in SQL) pause the run for their values first.
        let parameterNames = pipeline.parameterNames(in: sql)
        guard parameterNames.isEmpty else {
            pendingParameterRun = PendingParameterRun(sql: sql, checkSQL: checkSQL,
                                                      names: parameterNames, tab: tab)
            return
        }
        let checked = checkSQL ?? sql
        confirming(tab, warnings: pipeline.safetyWarnings(in: checked), writes: pipeline.mayWrite(checked)) {
            [console] in tab.task = Task { await console.run(tab, sqlToRun: sql) }
        }
    }

    private func isReadOnly(_ tab: QueryTab) -> Bool {
        tab.session.flatMap { connections.profile(id: $0.id) }?.isReadOnly ?? false
    }

    var currentIsReadOnly: Bool {
        guard let id = console.currentProfileID, let profile = connections.profile(id: id) else { return false }
        return profile.isReadOnly
    }

    /// Spotlight-style global search (double-Shift).
    var showingSpotlight = false {
        didSet {
            // The index holds an item per column across every cached profile —
            // only needed while the palette is open, so don't keep it resident.
            if oldValue, !showingSpotlight {
                spotlightIndex = []
                spotlightIndexSignature = -1
            }
        }
    }
    /// A schema-tree item to expand/scroll to after a spotlight selection.
    var schemaReveal: SchemaRevealTarget?
    /// Cached schema per profile. Persisted, so search reaches connections that
    /// aren't open — including across launches. Names only, no row data.
    private var schemaCache: [UUID: CachedSchema] = [:]
    @ObservationIgnored private let schemaCacheStore = SchemaCacheStore(
        fileURL: (try? SchemaCacheStore.defaultURL())
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("tessera-schema-cache.json"))

    /// Records a freshly introspected schema and writes it out.
    private func cacheSchema(_ tree: DatabaseTree, for profileID: UUID) {
        schemaCache[profileID] = CachedSchema(tree: tree, updatedAt: Date())
        persistSchema(for: profileID)
    }

    /// Persists one connection's cached schema without ever sharing its value graph
    /// across threads: the encode runs here on the main actor (which exclusively
    /// owns the `CachedSchema` COW buffers), and only the resulting flat `Data` is
    /// handed to a background writer. Sharing the graph via a shallow
    /// `Task.detached` snapshot instead risked a use-after-free — the crash that
    /// surfaced as a corrupt `SchemaColumn` dealloc in `cacheSchema`. Each
    /// connection has its own writer, which serializes and coalesces, so a burst of
    /// refreshes can't land an older snapshot last.
    private func persistSchema(for profileID: UUID) {
        guard let entry = schemaCache[profileID],
              let data = schemaCacheStore.encode(entry) else { return }
        schemaCacheWriter(for: profileID).submit(data)
    }

    /// Forgets a connection's cached schema, on disk too.
    ///
    /// The delete goes through the same writer as the saves: a refresh's snapshot
    /// may still be in flight, and a delete that overtook it would leave the file
    /// recreated behind the connection the user just removed.
    private func discardCachedSchema(for profileID: UUID) {
        schemaCache[profileID] = nil
        schemaCacheWriter(for: profileID).submitRemoval()
        // Keep the writer for the lifetime of the model. An undo can restore the
        // same profile id immediately; reusing this queue prevents the old removal
        // from overtaking a new cache write on a second writer.
    }

    @ObservationIgnored private var schemaCacheWriters: [UUID: SnapshotWriter] = [:]

    private func schemaCacheWriter(for profileID: UUID) -> SnapshotWriter {
        if let writer = schemaCacheWriters[profileID] { return writer }
        let writer = SnapshotWriter { [schemaCacheStore] in
            schemaCacheStore.write($0, for: profileID)
        } remove: { [schemaCacheStore] in
            schemaCacheStore.remove(profileID)
        }
        schemaCacheWriters[profileID] = writer
        return writer
    }

    /// When a connection's cached schema was last read, for the search UI.
    func cachedSchemaDate(for profileID: UUID) -> Date? { schemaCache[profileID]?.updatedAt }

    @ObservationIgnored private var lastShiftTap: TimeInterval = 0
    @ObservationIgnored private var shiftWasDown = false
    @ObservationIgnored private var shiftTapCandidate = false
    @ObservationIgnored private var monitorInstalled = false

    /// Installs the double-Shift local event monitor once. Watches key presses too,
    /// so shift held while typing capitals doesn't count as a tap.
    func installShiftMonitor() {
        guard !monitorInstalled else { return }
        monitorInstalled = true
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            if let self {
                MainActor.assumeIsolated {
                    if event.type == .keyDown { self.shiftTapCandidate = false }
                    else { self.flagsChanged(event) }
                }
            }
            return event
        }
    }

    // MARK: Command targets

    // Runnable whenever a tab has a connection and isn't mid-connect/mid-run — a
    // disconnected tab reconnects on run.
    var canRun: Bool {
        guard let tab = console.activeTab, tab.session != nil, !tab.isRunning,
              tab.kind.hasResults else { return false }
        return console.status != .connecting
    }
    var isRunning: Bool { console.activeTab?.isRunning ?? false }
    var isConnected: Bool { console.status == .ready }
    var canEditRows: Bool { console.activeTab?.isEditable ?? false }
    var hasPendingChanges: Bool { console.activeTab?.hasEdits ?? false }

    /// Selecting a connection: activate (or create) its session + a tab; connect only
    /// if it isn't already live. Used for an explicit connect action (double-click,
    /// ⌘↩) — never for a plain click, which must stay a side-effect-free selection
    /// so building a multi-selection (⌘/⇧-click, to drag several items into a
    /// folder) doesn't fire off a connection attempt on every row it touches.
    func connect(nodeID: UUID?) {
        guard let nodeID, let profileID = connections.profileID(forNode: nodeID) else { return }
        connectProfile(profileID: profileID)
    }

    /// A plain click on a connection: makes it "current" (so the schema sidebar
    /// follows it) without connecting — safe to call on every click, including ones
    /// that are just extending a multi-selection, since it never touches the network.
    /// Switching to an already-connected session this way still works exactly like
    /// before; only a genuinely new connection attempt is deferred to `connect`.
    // MARK: Tab restoration

    /// What the file holds, so an unchanged workspace isn't written again.
    @ObservationIgnored private var savedTabs: SavedTabsDocument?

    /// Snapshots the open tabs (shape only, no results) for the next launch.
    private func saveOpenTabs() {
        let document = SavedTabsDocument(
            tabs: console.tabs.map { tab in
                let kind: SavedTab.Kind = switch tab.kind {
                case .console: .console
                case .data: .data
                case .diagram: .diagram
                case .comparison: .comparison
                case .mcpActivity: .mcpActivity
                case .redisKeys: .redisKeys
                }
                var diagramTable: String?
                if case .table(let table)? = tab.diagram?.scope { diagramTable = table }
                return SavedTab(kind: kind,
                                profileID: tab.comparison?.sourceID ?? tab.session?.id,
                                title: tab.title,
                                sql: tab.sql,
                                dataSchema: tab.dataSchema,
                                dataTable: tab.dataTable,
                                // The key browser's pattern rides the filter slot.
                                filterWhere: tab.kind == .redisKeys ? tab.redisPattern
                                                                    : tab.filterWhere,
                                sortOrder: tab.sortOrder.map {
                                    SavedTab.SavedSortKey(column: $0.column, ascending: $0.ascending)
                                },
                                pageLimit: tab.pageLimit,
                                diagramSchema: tab.diagram?.schemaName,
                                diagramTable: diagramTable,
                                comparisonTarget: tab.comparison?.targetID)
            },
            activeIndex: console.tabs.firstIndex(where: { $0.id == console.activeTabID }),
            layout: encodePane(console.workspace.root))
        guard document != savedTabs else { return }
        savedTabs = document
        SavedTabsStore.save(document)
    }

    /// Serialises the pane tree, referring to tabs by their index in the saved list.
    private func encodePane(_ node: PaneNode) -> SavedPane {
        func indexOf(_ id: UUID) -> Int? { console.tabs.firstIndex { $0.id == id } }
        if let group = node.group {
            return SavedPane(tabs: group.tabIDs.compactMap(indexOf),
                             active: group.activeID.flatMap(indexOf))
        }
        return SavedPane(axis: node.axis?.rawValue,
                         fraction: node.fractions.first,
                         children: node.children.map(encodePane))
    }

    /// Rebuilds a pane node from a saved one, mapping tab indices back to the
    /// freshly restored tabs (`nil` for entries that couldn't be recreated).
    private func decodePane(_ saved: SavedPane, restored: [QueryTab?]) -> PaneNode? {
        func tab(_ index: Int) -> QueryTab? { restored.indices.contains(index) ? restored[index] : nil }
        if let axisRaw = saved.axis, let axis = SplitAxis(rawValue: axisRaw), let children = saved.children {
            let nodes = children.compactMap { decodePane($0, restored: restored) }
            guard nodes.count == 2 else { return nodes.first }   // a dropped child collapses the split
            let fraction = saved.fraction ?? 0.5
            return PaneNode(axis: axis, children: nodes, fractions: [fraction, 1 - fraction])
        }
        let ids = (saved.tabs ?? []).compactMap { tab($0)?.id }
        guard !ids.isEmpty else { return nil }
        let active = saved.active.flatMap { tab($0)?.id } ?? ids.first
        return PaneNode(group: TabGroup(tabIDs: ids, activeID: active))
    }

    /// Recreates the previous launch's tabs. Nothing connects or runs — a
    /// console/data tab loads on its first Run/Refresh, and diagrams render
    /// from the cached schema.
    private func restoreOpenTabs() {
        guard console.tabs.isEmpty, let document = SavedTabsStore.load(),
              !document.tabs.isEmpty else { return }
        // Saved index → restored tab (nil for entries that couldn't be
        // recreated), so a dropped tab can't shift which one gets activated.
        var restored: [QueryTab?] = []
        for saved in document.tabs {
            let session = saved.profileID
                .flatMap { connections.profile(id: $0) }
                .map { ensureSession(profile: $0) }
            switch saved.kind {
            case .diagram:
                guard let session, let schema = saved.diagramSchema else {
                    restored.append(nil)
                    continue
                }
                let scope: DiagramModel.Scope = saved.diagramTable.map { .table($0) } ?? .schema
                // openDiagram is a no-op when the schema is no longer in the cache;
                // only record a tab if one was actually appended, or the positional
                // index map desyncs and a tab ends up in two panes.
                let before = console.tabs.count
                console.openDiagram(schema: schema, scope: scope, on: session)
                restored.append(console.tabs.count > before ? console.tabs.last : nil)
            case .comparison:
                let tab = QueryTab(title: saved.title)
                tab.session = session
                tab.kind = .comparison
                tab.comparison = SchemaComparisonModel(
                    sourceID: session?.id,
                    targetID: saved.comparisonTarget.flatMap { connections.profile(id: $0)?.id })
                tab.comparison?.surroundings = comparisonSurroundings
                console.tabs.append(tab)
                restored.append(tab)
            case .mcpActivity:
                let tab = QueryTab(title: saved.title)
                tab.kind = .mcpActivity
                console.tabs.append(tab)
                restored.append(tab)
            case .data:
                let tab = QueryTab(title: saved.title, sql: saved.sql)
                tab.session = session
                tab.kind = .data
                tab.dataSchema = saved.dataSchema
                tab.dataTable = saved.dataTable
                tab.filterWhere = saved.filterWhere
                tab.sortOrder = (saved.sortOrder ?? []).map {
                    QueryTab.SortKey(column: $0.column, ascending: $0.ascending)
                }
                tab.pageLimit = QueryTab.clampedPageLimit(saved.pageLimit)
                console.tabs.append(tab)
                restored.append(tab)
            case .console:
                let tab = QueryTab(title: saved.title, sql: saved.sql)
                tab.session = session
                console.tabs.append(tab)
                restored.append(tab)
            case .redisKeys:
                let tab = QueryTab(title: saved.title)
                tab.session = session
                tab.kind = .redisKeys
                tab.redisPattern = saved.filterWhere   // the pattern rides the filter slot
                console.tabs.append(tab)
                restored.append(tab)
            }
        }
        // Rebuild the pane layout before activating, so the active tab's pane can
        // take focus. Falls back to a single pane when there's no saved layout.
        if let layout = document.layout, let root = decodePane(layout, restored: restored) {
            console.workspace.root = root
            console.workspace.focusedGroupID = root.allGroups.first?.id
        }
        if let index = document.activeIndex, restored.indices.contains(index),
           let tab = restored[index] {
            console.activate(tab)
        } else if let last = console.tabs.last {
            console.activate(last)
        }
        console.adoptRestoredTabs()
    }

    func viewConnection(nodeID: UUID?) {
        guard let nodeID, let profileID = connections.profileID(forNode: nodeID),
              let profile = connections.profile(id: profileID) else { return }
        console.selectSession(ensureSession(profile: profile))
    }

    func connectProfile(profileID: UUID) {
        guard let profile = connections.profile(id: profileID) else { return }
        let session = ensureSession(profile: profile)
        // Just make it current: no empty query tab you'd have to close before
        // double-clicking the table you actually wanted.
        console.selectSession(session)
        guard !session.isReady, !session.isConnecting else {
            // Already live: a Redis connection still surfaces its key browser.
            if profile.kind.isKeyValue, session.isReady {
                Task { await console.openRedisKeys(on: session) }
            }
            return
        }
        Task {
            await openSession(session, profile: profile)
            // Redis has no schema tree to land in — the key browser is the
            // equivalent of "show me the data", so open it right away.
            if profile.kind.isKeyValue, session.isReady {
                await console.openRedisKeys(on: session)
            }
        }
    }

    /// Connections offered in a tab's connection picker, each with its organizer
    /// breadcrumb so the picker can rank by proximity.
    var connectionOptions: [ConnectionOption] {
        withServers(connections.profiles.map {
            ConnectionOption(id: $0.id, name: $0.name, path: connections.path(forProfile: $0.id))
        })
    }

    /// Adds the server to options that have the same name in the same folder.
    private func withServers(_ options: [ConnectionOption]) -> [ConnectionOption] {
        let counts = Dictionary(grouping: options) { $0.path + [$0.name] }.mapValues(\.count)
        return options.map { option in
            guard counts[option.path + [option.name], default: 0] > 1, let profile = connections.profile(id: option.id) else { return option }
            var option = option
            option.server = profile.kind == .sqlite ? profile.database : "\(profile.host):\(profile.port)/\(profile.database)"
            return option
        }
    }

    /// Points the active tab at a connection (creating a tab if none), connecting it.
    func selectConnection(_ profileID: UUID) {
        guard let profile = connections.profile(id: profileID) else { return }
        let session = ensureSession(profile: profile)
        if let tab = console.activeTab {
            console.rebind(tab, to: session)
            guard tab.session === session else { return }
        } else {
            console.addTab(boundTo: session)
        }
        if !session.isReady, !session.isConnecting {
            Task { await openSession(session, profile: profile) }
        }
    }

    /// The session for a profile, with its name/folder location kept in sync so tabs
    /// can disambiguate same-named connections.
    private func ensureSession(profile: ConnectionProfile) -> ConnectionSession {
        let session = console.ensureSession(profile: profile)
        session.name = profile.name
        session.colorName = profile.color
        let (location, place) = place(ofProfile: profile.id)
        if session.location != location { session.location = location }
        if session.place != place { session.place = place }
        return session
    }

    /// Where each connection lives. Kept, because telling namesakes apart takes all of them.
    @ObservationIgnored private var places: [UUID: ConnectionPlace]?

    private func place(ofProfile id: UUID) -> (location: [String], place: ConnectionPlace) {
        let places = places ?? ConnectionPlace.places(of: connections.profiles.map {
            .init(id: $0.id, name: $0.name, path: connections.path(forProfile: $0.id))
        })
        self.places = places
        return (connections.path(forProfile: id), places[id] ?? ConnectionPlace())
    }

    /// The connection's name, and its place only if it isn't the only one called that.
    func connectionTitle(ofProfile id: UUID) -> String? {
        guard let name = connections.profile(id: id)?.name else { return nil }
        let place = place(ofProfile: id).place
        return place.isNameShared && !place.label.isEmpty ? "\(name) · \(place.label)" : name
    }

    /// Brings the open connections in line after a rename or a move, of theirs or of a
    /// namesake or folder.
    private func syncPlaces() {
        places = nil
        for session in console.sessions {
            let (location, place) = place(ofProfile: session.id)
            if session.location != location { session.location = location }
            if session.place != place { session.place = place }
        }
    }

    func disconnect(profileID: UUID) {
        guard let session = console.session(for: profileID), console.confirmsDisconnecting([session]) else { return }
        Task { await session.close() }
    }

    /// A failed session isn't actually connected to anything — only ready and
    /// in-flight sessions count as something "Disconnect All" can act on.
    var hasActiveConnections: Bool {
        console.sessions.contains { $0.isReady || $0.isConnecting }
    }

    /// Disconnects every live or connecting session (the toolbar "Disconnect All").
    func disconnectAll() {
        let live = console.sessions.filter { $0.isReady || $0.isConnecting }
        guard console.confirmsDisconnecting(live) else { return }
        for session in live {
            Task { await session.close() }
        }
    }

    /// A session with no query activity for this long auto-disconnects, so a
    /// forgotten tab doesn't keep a database connection open indefinitely.
    private static let idleDisconnectAfter: TimeInterval = 5 * 60
    private static let idleSweepInterval: Duration = .seconds(60)

    /// Runs forever in the background, closing sessions idle past the threshold.
    /// Started once from `init()`.
    private func startIdleDisconnectSweep() {
        Task { [weak self] in
            while true {
                try? await Task.sleep(for: Self.idleSweepInterval)
                guard let self else { return }
                self.disconnectIdleSessions()
            }
        }
    }

    private func disconnectIdleSessions() {
        let now = Date()
        for session in console.sessions where session.isReady {
            guard now.timeIntervalSince(session.lastActivityAt) >= Self.idleDisconnectAfter else { continue }
            Task { [console] in
                // Re-checked here, immediately before closing, not just above: a query
                // can start in the gap between scheduling this task and it running,
                // and a running query or unsaved edits mean the tab is still very much
                // in use even without a fresh timestamp.
                // A console's transaction, temporary tables and `SET`s would go down
                // with the connection, so those keep it open too.
                guard await !session.holdsState(),
                      now.timeIntervalSince(session.lastActivityAt) >= Self.idleDisconnectAfter,
                      !console.tabs.contains(where: { $0.session === session && ($0.isRunning || $0.hasEdits) })
                else { return }
                await session.close(reason: "Disconnected after 5 minutes idle")
            }
        }
    }

    func reconnect(profileID: UUID) {
        guard let profile = connections.profile(id: profileID) else { return }
        let session = ensureSession(profile: profile)
        guard console.confirmsDisconnecting([session]) else { return }
        Task {
            await session.close()
            await openSession(session, profile: profile)
        }
    }

    /// Switches the connection to another database by reconnecting to it (Postgres
    /// cannot change database on a live connection). The choice sticks across
    /// auto-reconnects via the session's `preferredDatabase`.
    func switchDatabase(profileID: UUID, to database: String) {
        guard let profile = connections.profile(id: profileID) else { return }
        let session = ensureSession(profile: profile)
        guard session.database != database, console.confirmsDisconnecting([session]) else { return }
        session.preferredDatabase = database
        Task {
            await session.close()
            await openSession(session, profile: profile)
        }
    }

    /// Opens a query tab bound to a connection, connecting it if needed.
    func newQueryTab(profileID: UUID) {
        guard let profile = connections.profile(id: profileID) else { return }
        let session = ensureSession(profile: profile)
        console.selectSession(session)
        console.addTab(boundTo: session)
        if !session.isReady, !session.isConnecting {
            Task { await openSession(session, profile: profile) }
        }
    }

    /// Opens a query tab on whatever connection the schema tree is showing.
    func newQueryTabForCurrentConnection() {
        guard let session = console.activeSession else { return }
        console.addTab(boundTo: session)
    }

    func introspect(profileID: UUID) {
        guard let session = console.session(for: profileID) else { return }
        Task { await session.refreshSchema() }
    }

    func isConnected(profileID: UUID) -> Bool { console.session(for: profileID)?.isReady ?? false }
    func isConnecting(profileID: UUID) -> Bool { console.session(for: profileID)?.isConnecting ?? false }

    /// Sidebar status dot for a connection.
    func connectionDot(profileID: UUID) -> ConnectionDot {
        guard let session = console.session(for: profileID) else { return .none }
        if session.isDisconnecting { return .disconnecting }
        return switch session.status {
        case .ready: .connected
        case .connecting: .connecting
        case .failed: .failed
        case .idle: .none
        }
    }

    /// Changes whenever any session's status changes, so the sidebar dots refresh.
    var sessionStatusVersion: Int {
        var hasher = Hasher()
        for session in console.sessions {
            hasher.combine(session.id)
            hasher.combine(session.status)
            hasher.combine(session.isDisconnecting)
        }
        return hasher.finalize()
    }

    private func openSession(_ session: ConnectionSession, profile: ConnectionProfile) async {
        let secrets: Secrets
        do {
            secrets = try await connections.secrets(for: profile)
        } catch {
            session.reportFailure(ConnectionsModel.keychainMessage(for: error))
            return
        }
        await session.open(profile: profile, secrets: secrets)
        // A contradicted SSH host key needs a decision, not just an error line —
        // surface the blocking dialog with the "trust the new key" way out.
        if let mismatch = session.hostKeyMismatch {
            hostKeyPrompt = HostKeyPrompt(profileID: profile.id, mismatch: mismatch)
        }
    }

    // MARK: SSH host keys

    /// A pending "the server's SSH host key changed" decision.
    struct HostKeyPrompt: Identifiable {
        let profileID: UUID
        let mismatch: SSHHostKeyMismatchError
        var id: String { "\(mismatch.host):\(mismatch.port)" }
    }

    var hostKeyPrompt: HostKeyPrompt?

    /// The dialog's "Trust New Key": records the presented key as the trusted
    /// one for the host and reconnects.
    func trustPresentedHostKey(_ prompt: HostKeyPrompt) {
        let mismatch = prompt.mismatch
        SSHHostKeyStore.standard().replace(
            host: mismatch.host, port: mismatch.port,
            algorithm: mismatch.presentedAlgorithm,
            keyBase64: mismatch.presentedKeyBase64)
        hostKeyPrompt = nil
        Task { _ = await ensureSessionReady(profileID: prompt.profileID) }
    }

    // MARK: Spotlight

    /// Handles the double-Shift shortcut from a local event monitor.
    func flagsChanged(_ event: NSEvent) {
        let flags = event.modifierFlags
        let rawShift = flags.contains(.shift)
        let hasOther = !flags.intersection([.command, .option, .control]).isEmpty

        if rawShift, !shiftWasDown {
            shiftTapCandidate = !hasOther // shift went down alone
        }
        if hasOther { shiftTapCandidate = false }
        if !rawShift, shiftWasDown { // shift released
            if shiftTapCandidate {
                if event.timestamp - lastShiftTap < 0.4 {
                    showingSpotlight = true
                    lastShiftTap = 0
                } else {
                    lastShiftTap = event.timestamp
                }
            }
            shiftTapCandidate = false
        }
        shiftWasDown = rawShift
    }

    /// A flat, pre-folded searchable entry. The Spotlight index is an array of
    /// these — built once per schema/connection change so each keystroke is a scan
    /// of the flat list (`SpotlightSearch.matches`: words against names and their
    /// context, with a typo-tolerant fallback), not a re-walk of every schema tree
    /// folding each name afresh.
    @ObservationIgnored private var spotlightIndex: [SpotlightEntry] = []
    /// Signature of the inputs the index was built from; when it changes (a schema
    /// is (re)introspected, or a connection is added/renamed/moved) the index is
    /// rebuilt. Stable order (over `profiles`) so an unchanged set hashes equal.
    @ObservationIgnored private var spotlightIndexSignature = -1

    private func spotlightSignature() -> Int {
        var hasher = Hasher()
        for profile in connections.profiles {
            hasher.combine(profile.id)
            hasher.combine(profile.name)
            hasher.combine(connections.path(forProfile: profile.id))
            hasher.combine(schemaCache[profile.id]?.updatedAt)
        }
        return hasher.finalize()
    }

    private func rebuildSpotlightIndex() {
        var items: [SpotlightEntry] = []
        for profile in connections.profiles {
            let path = connections.path(forProfile: profile.id)
            // Context strings are built once per level and shared (copy-on-write)
            // by every entry beneath, so a large schema costs one per table.
            items.append(SpotlightEntry(kind: .connection, profileID: profile.id,
                                       connectionName: profile.name, path: path,
                                       schema: nil, table: nil, column: nil, indexName: nil,
                                       lowerTitle: SpotlightSearch.fold(profile.name),
                                       lowerContext: SpotlightEntry.foldContext(path)))
            guard let tree = schemaCache[profile.id]?.tree else { continue }
            let connectionContext = SpotlightEntry.foldContext(path + [profile.name])
            for namespace in tree.schemas {
                items.append(SpotlightEntry(kind: .schema, profileID: profile.id,
                                           connectionName: profile.name, path: path,
                                           schema: namespace.name, table: nil, column: nil,
                                           indexName: nil, lowerTitle: SpotlightSearch.fold(namespace.name),
                                           lowerContext: connectionContext))
                let schemaContext = SpotlightEntry.foldContext(path + [profile.name, namespace.name])
                for table in namespace.tables {
                    items.append(SpotlightEntry(kind: .table, profileID: profile.id,
                                               connectionName: profile.name, path: path,
                                               schema: namespace.name, table: table.name, column: nil,
                                               indexName: nil, lowerTitle: SpotlightSearch.fold(table.name),
                                               lowerContext: schemaContext))
                    let tableContext = SpotlightEntry.foldContext(
                        path + [profile.name, namespace.name, table.name])
                    for column in table.columns {
                        items.append(SpotlightEntry(kind: .column, profileID: profile.id,
                                                   connectionName: profile.name, path: path,
                                                   schema: namespace.name, table: table.name,
                                                   column: column.name, indexName: nil,
                                                   lowerTitle: SpotlightSearch.fold(column.name),
                                                   lowerContext: tableContext))
                    }
                    for index in table.indexes {
                        items.append(SpotlightEntry(kind: .index, profileID: profile.id,
                                                   connectionName: profile.name, path: path,
                                                   schema: namespace.name, table: table.name,
                                                   column: nil, indexName: index.name,
                                                   lowerTitle: SpotlightSearch.fold(index.name),
                                                   lowerContext: tableContext))
                    }
                }
            }
        }
        spotlightIndex = items
    }

    /// Matches for the ⌘K palette.
    ///
    /// The index is (re)built here, where the schema trees live; the scan itself
    /// runs on a background task over a snapshot of it, because a machine with a
    /// few large schemas cached indexes hundreds of thousands of names and going
    /// through them takes hundreds of milliseconds.
    func spotlightResults(query: String) async -> [SpotlightResult] {
        let needle = SpotlightSearch.normalize(query)
        guard !needle.isEmpty else { return [] }

        let signature = spotlightSignature()
        if signature != spotlightIndexSignature {
            rebuildSpotlightIndex()
            spotlightIndexSignature = signature
        }
        let entries = spotlightIndex
        let scan = Task.detached(priority: .userInitiated) {
            SpotlightSearch.matches(in: entries, needle: needle)
        }
        // A detached task does not inherit cancellation: forward it, so a scan
        // for a query the user has already typed past stops instead of running on.
        let matches = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }

        // Live/cached badge is runtime state (session readiness), so it's resolved
        // here rather than baked into the index — and only for what is shown.
        return matches.map { entry in
            SpotlightResult(kind: entry.kind, profileID: entry.profileID,
                            connectionName: entry.connectionName, path: entry.path,
                            schema: entry.schema, table: entry.table, column: entry.column,
                            indexName: entry.indexName,
                            isCached: !(console.session(for: entry.profileID)?.isReady ?? false))
        }
    }

    /// Opens the connection for a spotlight result and navigates to its context.
    func open(_ result: SpotlightResult) {
        showingSpotlight = false
        guard let profile = connections.profile(id: result.profileID) else { return }
        Task {
            let session = ensureSession(profile: profile)
            console.selectSession(session)
            if let nodeID = connections.firstNodeID(forProfile: result.profileID) { selection = nodeID }
            // A table hit gets its tab before the connect, so the workspace shows
            // what is happening ("Connecting to …") instead of only the sidebar.
            let pendingTab = result.table.flatMap { table in
                result.schema.map { console.showTable(schema: $0, table: table, on: session) }
            }
            if !session.isReady {
                if session.isConnecting {
                    // Someone else (the organizer) is already connecting — wait for
                    // it rather than starting a second connect or failing the load.
                    await session.settled()
                } else {
                    await openSession(session, profile: profile)
                }
                guard session.isReady else {
                    // Loading now would just retry the connect through `ensureReady`;
                    // show why it failed in the tab instead.
                    pendingTab?.errorMessage = session.errorMessage ?? String(localized: "Not connected")
                    return
                }
            }
            if let table = result.table, let schema = result.schema {
                // Picking a table opens the browsable data view, the same as
                // double-clicking it in the schema tree — not a SELECT in a console tab.
                // Pass the session: a tab from another connection would otherwise win.
                await console.openTable(schema: schema, table: table, on: session)
                if let column = result.column { console.activeTab?.scrollToColumn = column }
                schemaReveal = SchemaRevealTarget(schema: schema, table: table, column: result.column)
            } else if result.kind == .schema, let schema = result.schema {
                schemaReveal = SchemaRevealTarget(schema: schema, table: nil, column: nil)
            }
        }
    }

    func runActiveQuery() {
        guard let tab = console.activeTab, tab.kind.hasResults, !tab.isRunning else { return }
        if tab.hasEdits {
            confirming(tab, warnings: [], writes: true) { [console] in
                tab.task = Task { await console.commitEdits(tab) }
            }
            return
        }
        // A data view has no editable SQL; ⌘↩ just refreshes it. The key
        // browser likewise re-runs its scan, not an (empty) command line.
        if tab.kind == .data {
            tab.task = Task { await console.reloadData(tab, refreshCount: true) }
            return
        }
        if tab.kind == .redisKeys {
            tab.task = Task { await console.reloadRedisKeys(tab) }
            return
        }
        whenConnected(tab) { [weak self] in self?.runConsole(tab) }
    }

    /// Runs `work` with the tab connected, or leaves the tab saying why it isn't. The
    /// server's settings decide where a string ends, so before that neither the statement
    /// under the cursor nor what it would destroy can be told for certain.
    private func whenConnected(_ tab: QueryTab, _ work: @escaping () -> Void) {
        guard let session = tab.session, !session.isReady else { return work() }
        tab.task = Task {
            if await console.connect(tab) { work() }
        }
    }

    private func runConsole(_ tab: QueryTab) {
        // A selection spanning several statements runs all of them. One statement —
        // or a fragment of one — falls through to the ordinary path, so highlighting
        // a bit of a query and running it behaves exactly as it always has.
        let steps = console.pipeline(for: tab).selectionSteps(in: tab.sql, range: tab.selectedRange)
        if steps.count > 1 {
            startBatch(steps, on: tab)
            return
        }
        switch console.resolveRunTarget(tab) {
        case .statement(let sql):
            guard !sql.isEmpty else { return NSSound.beep() }
            runChecked(sql, on: tab)
        case .ambiguous(let choice):
            pendingRun = choice
            pendingRunTab = tab
            showingRunChoice = true
        }
    }

    /// Confirms a multi-statement selection, unless the user has turned that off.
    ///
    /// Placeholders pause it first, like any single run: the whole selection is
    /// scanned at once, so one prompt covers every step and a `:name` shared
    /// between statements is asked about only once.
    private func startBatch(_ steps: [SQLBatchStep], on tab: QueryTab) {
        let pipeline = console.pipeline(for: tab)
        var parameterNames: [String] = []
        for step in steps {
            for name in pipeline.parameterNames(in: step.sql) where !parameterNames.contains(name) {
                parameterNames.append(name)
            }
        }
        guard parameterNames.isEmpty else {
            pendingParameterRun = PendingParameterRun(sql: "", checkSQL: nil,
                                                     names: parameterNames, tab: tab, steps: steps)
            return
        }
        let warnings = steps.flatMap { pipeline.safetyWarnings(in: $0.sql) }
        // "Don't ask again" silences the reminder that a selection holds several
        // statements — never a destructive-statement warning. A convenience checkbox
        // must not be able to switch off the guard against an unqualified DELETE.
        let writesToReadOnly = isReadOnly(tab) && steps.contains { pipeline.mayWrite($0.sql) }
        guard BatchRunSettings.confirms || !warnings.isEmpty || writesToReadOnly else {
            tab.task = Task { await console.runBatch(tab, steps: steps) }
            return
        }
        pendingBatch = PendingBatch(steps: steps, warnings: warnings,
                                    writesToReadOnly: writesToReadOnly, tab: tab)
        showingBatchConfirm = true
    }

    func confirmBatchRun() {
        guard let pending = pendingBatch else { return }
        pendingBatch = nil
        pending.tab.task = Task { await console.runBatch(pending.tab, steps: pending.steps) }
    }

    func cancelBatchRun() { pendingBatch = nil }

    /// ⌘R: refresh whatever the active tab shows — re-run a console query, reload a
    /// table view, or rebuild a diagram — reconnecting a dropped session first
    /// (`runActiveQuery`/`refreshDiagram` both go through `ensureReady`). Uniform
    /// across tab kinds, and works while disconnected so it can trigger the connect.
    func refreshActiveTab() {
        guard let tab = console.activeTab else { return }
        switch tab.kind {
        case .console, .data:
            runActiveQuery()
        case .redisKeys:
            tab.task = Task { await console.reloadRedisKeys(tab) }
        case .diagram:
            tab.task = Task { await console.refreshDiagram(tab) }
        case .comparison:
            compareSchemas(in: tab)
        case .mcpActivity:
            break   // always up to date
        }
    }

    // MARK: Comparing schemas

    /// Opens a comparison that starts from a connection, or from the one in use.
    /// With both sides given it compares right away.
    func openComparison(profileID: UUID? = nil, with otherID: UUID? = nil) {
        let candidate = profileID ?? console.currentProfileID
        let first = candidate.flatMap { connections.profile(id: $0) }.flatMap { $0.kind.isKeyValue ? nil : $0.id }
        let tab = console.openComparison(source: first, target: otherID, session: first
            .flatMap { connections.profile(id: $0) }.map { ensureSession(profile: $0) })
        tab.comparison?.surroundings = comparisonSurroundings
        if otherID != nil { compareSchemas(in: tab) }
    }

    private var comparisonSurroundings: SchemaComparisonModel.Surroundings {
        .init(connection: { [weak self] in self?.comparedConnection($0) },
              connect: { [weak self] in
                  guard let self else { throw CancellationError() }
                  return try await self.comparisonSession($0)
              })
    }

    private func comparedConnection(_ id: UUID) -> ComparedConnection? {
        connections.profile(id: id).map { profile in
            ComparedConnection(
                id: id, name: profile.name, path: connections.path(forProfile: id), host: profile.host, port: profile.port,
                database: profile.kind == .sqlite ? (profile.database as NSString).lastPathComponent : profile.database,
                isReadOnly: profile.isReadOnly, color: profile.color,
                server: console.session(for: id)?.serverVersion.map { "\(profile.kind.displayName) \($0)" })
        }
    }

    /// The connections one side can be compared with, or any SQL one while it's unchosen.
    func comparisonOptions(with other: UUID?) -> [ConnectionOption] {
        let otherProfile = other.flatMap { connections.profile(id: $0) }
        return withServers(connections.profiles.filter { profile in
            profile.id != other && (otherProfile.map { profile.kind.isComparable(with: $0.kind) } ?? !profile.kind.isKeyValue)
        }.map { profile in
            ConnectionOption(id: profile.id, name: profile.name, path: connections.path(forProfile: profile.id),
                             color: profile.color,
                             isReadOnly: profile.isReadOnly,
                             isNamesake: profile.name == otherProfile?.name)
        })
    }

    /// Chooses a side of a comparison, and compares once there are two.
    func chooseForComparison(_ profileID: UUID, isSource: Bool, in tab: QueryTab) {
        guard let comparison = tab.comparison, let profile = connections.profile(id: profileID) else { return }
        var other = isSource ? comparison.targetID : comparison.sourceID
        // What was chosen against another engine no longer fits.
        if let kind = other.flatMap({ connections.profile(id: $0)?.kind }), other == profileID || !kind.isComparable(with: profile.kind) {
            other = nil
        }
        tab.stop()
        let pair: (UUID?, UUID?) = isSource || other == nil ? (profileID, other) : (other, profileID)
        (comparison.sourceID, comparison.targetID) = pair
        if let source = pair.0.flatMap({ connections.profile(id: $0) }) { bind(tab, to: source) }
        compareSchemas(in: tab, restarting: true)
    }

    /// Swaps the sides of a comparison; with a script in the making, which of them it changes.
    func turnComparison(in tab: QueryTab) {
        guard let comparison = tab.comparison, !tab.isRunning else { return }
        guard comparison.changing == nil else { return comparison.turnScript() }
        comparison.swapSides()
        if let source = comparison.sourceID.flatMap({ connections.profile(id: $0) }) { bind(tab, to: source) }
    }

    /// Moves a comparison tab over to its source, and the schema tree with it.
    private func bind(_ tab: QueryTab, to source: ConnectionProfile) {
        let session = ensureSession(profile: source)
        tab.session = session
        if console.activeTabID == tab.id { console.selectSession(session) }
    }

    func compareSchemas(in tab: QueryTab, restarting: Bool = false) {
        guard let comparison = tab.comparison, comparison.isReadyToCompare, restarting || !tab.isRunning else { return }
        let earlier = tab.task
        tab.task = Task {
            await earlier?.value
            guard !Task.isCancelled else { return }
            tab.isRunning = true
            await comparison.compare()
            tab.isRunning = false
        }
    }

    /// Opens the script of a comparison as a console on the side it changes. Running it is
    /// up to the user.
    func openComparisonScript(in tab: QueryTab) {
        guard let comparison = tab.comparison, let script = comparison.script, !comparison.isWriting,
              let direction = comparison.direction,
              let changed = comparison.changedID.flatMap({ connections.profile(id: $0) }) else { return }
        console.addTab(boundTo: ensureSession(profile: changed))
        guard let opened = console.activeTab, opened !== tab else { return }
        opened.title = String(localized: "Script: \(direction.model) → \(direction.changed)")
        opened.sql = script.text
        opened.comparisonTabID = tab.id
    }

    func saveComparisonScript(in tab: QueryTab) {
        guard let comparison = tab.comparison, let script = comparison.script, !comparison.isWriting,
              let direction = comparison.direction else { return }
        let panel = NSSavePanel()
        panel.directoryURL = ExportSettings.directory
        panel.nameFieldStringValue = ExportSettings.fileName(
            base: "\(direction.model)_\(direction.changed)", extension: "sql")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try script.text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    func editConnection(profileID: UUID) {
        guard let node = connections.organizer.refs(toProfile: profileID).first else { return }
        editConnection(nodeID: node.id)
    }

    private func comparisonSession(_ profileID: UUID) async throws -> ConnectionSession {
        // Connecting doesn't stop when its caller is cancelled, so it isn't waited for
        // directly: Stop has to work meanwhile.
        let (outcomes, outcome) = AsyncStream.makeStream(of: ConnectionSession?.self)
        Task {
            outcome.yield(await ensureSessionReady(profileID: profileID))
            outcome.finish()
        }
        var connected: ConnectionSession?
        for await session in outcomes { connected = session }
        try Task.checkCancellation()
        if let connected { return connected }
        let session = console.session(for: profileID)
        throw ConnectionUnavailable(message: [session?.pathLabel, session?.errorMessage ?? String(localized: "Not connected")]
            .compactMap(\.self).joined(separator: ": "))
    }

    var canRefreshActiveTab: Bool { console.activeTab.map { $0.kind != .mcpActivity } ?? false }

    func runResolved(_ sql: String) {
        guard let tab = pendingRunTab else { return }
        pendingRun = nil
        pendingRunTab = nil
        runChecked(sql, on: tab)
    }

    /// A SQL console — Redis commands have no layout to format.
    var canFormat: Bool {
        guard let tab = console.activeTab, tab.kind == .console else { return false }
        return tab.session?.engine != .redis
    }

    /// Lays out the active console's selection, or all of it when nothing is selected.
    func formatActiveQuery() {
        guard canFormat else { return }
        console.activeTab?.formatRequested = true
    }

    var canExplain: Bool {
        guard let tab = console.activeTab, let session = tab.session, !tab.isRunning,
              tab.kind.hasResults,
              session.pipeline.supportsExplain else { return false }
        // Running anything replaces the result and clears pending edits — don't let
        // a reflexive ⌘E eat unsaved changes.
        return !tab.hasEdits
    }

    /// Disabled where the dialect has no separate analyzing form (SQLite's
    /// EXPLAIN QUERY PLAN is its only plan statement).
    var canExplainAnalyze: Bool {
        guard canExplain, let dialect = console.activeTab?.session?.dialect else { return false }
        return dialect.explainPrefix(analyze: true).prefix != dialect.explainPrefix(analyze: false).prefix
    }

    /// EXPLAIN (or its analyzing variant) for the statement under the cursor — the
    /// plan lands in the results grid like any query, without touching the editor
    /// text. The analyzing variants actually execute the statement, so they go
    /// through the same destructive-statement confirmation as a normal run.
    func explainActiveQuery(analyze: Bool) {
        guard let tab = console.activeTab, let session = tab.session,
              !tab.isRunning, !tab.hasEdits,
              // No plans for this engine (Redis): the dialect's empty prefix
              // would otherwise run the command itself, bypassing every scan.
              session.pipeline.supportsExplain else { return }
        whenConnected(tab) { [weak self] in self?.explain(tab, on: session, analyze: analyze) }
    }

    private func explain(_ tab: QueryTab, on session: ConnectionSession, analyze: Bool) {
        let sql: String
        if tab.kind == .data {
            sql = tab.sql   // the generated SELECT for this data view
        } else {
            switch console.resolveRunTarget(tab) {
            case .statement(let statement): sql = statement
            case .ambiguous(let choice): sql = choice.statement
            }
        }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Prefer the structured (JSON / MySQL-tree) form the plan view can parse;
        // an engine without one for this mode keeps the raw-grid behavior.
        let prefix: String
        let executes: Bool
        if let structured = session.dialect.structuredExplain(analyze: analyze) {
            (prefix, executes) = (structured.prefix, structured.executes)
            tab.expectedPlan = .init(sql: prefix + trimmed, format: structured.format,
                                     analyze: analyze)
        } else {
            (prefix, executes) = session.dialect.explainPrefix(analyze: analyze)
            tab.expectedPlan = nil
        }
        let prefixed = prefix + trimmed
        // Plain EXPLAIN only plans, so the statement inside it needs no confirmation.
        runChecked(prefixed, checking: executes ? trimmed : prefixed, on: tab)
    }

    func stopActiveQuery() {
        guard let tab = console.activeTab else { return }
        console.cancel(tab)
    }
    func newTab() { console.addTab() }
    func closeActiveTab() { if let id = console.activeTabID { console.closeTab(id) } }

    func selectTab(_ index: Int) {
        guard console.tabs.indices.contains(index) else { return }
        console.activate(console.tabs[index])
    }

    func refreshSchema() {
        guard let session = console.activeSession else { return }
        Task { await session.refreshSchema() }
    }
    func showHistory() { showingHistory = true }

    /// A tab bound to the connection a history entry came from: reuses the active
    /// console tab if it already targets that connection, otherwise opens a new one
    /// (connecting the session first). Falls back to the active tab when the origin
    /// is unknown (older entry) or the connection was deleted.
    private func historyTab(for entry: QueryHistoryEntry) async -> QueryTab? {
        guard let profileID = entry.profileID, let profile = connections.profile(id: profileID) else {
            if console.activeTab == nil || console.activeTab?.kind != .console { console.addTab() }
            return console.activeTab
        }
        let session = ensureSession(profile: profile)
        if !session.isReady, !session.isConnecting { await openSession(session, profile: profile) }
        if console.activeTab?.session?.id != session.id || console.activeTab?.kind != .console {
            console.addTab(boundTo: session)
        }
        return console.activeTab
    }

    /// Loads a history entry: a table view reopens as a data view, a query loads into
    /// a tab bound to its original connection (without running).
    func loadHistoryEntry(_ entry: QueryHistoryEntry) {
        if entry.isTableView { openHistoryTable(entry); return }
        Task {
            guard let tab = await historyTab(for: entry) else { return }
            tab.sql = entry.sql
        }
    }

    /// Re-runs a history entry against the connection it originally ran on; a table
    /// view reopens as a data view, a query runs in a console tab.
    func runHistoryEntry(_ entry: QueryHistoryEntry) {
        if entry.isTableView { openHistoryTable(entry); return }
        Task {
            guard let tab = await historyTab(for: entry) else { return }
            tab.sql = entry.sql
            runChecked(entry.sql, on: tab)
        }
    }

    /// Reopens a table-view history entry as a data view on its original connection.
    private func openHistoryTable(_ entry: QueryHistoryEntry) {
        guard let schema = entry.schema, let table = entry.table else { return }
        Task {
            if let profileID = entry.profileID, let profile = connections.profile(id: profileID) {
                let session = ensureSession(profile: profile)
                if !session.isReady, !session.isConnecting { await openSession(session, profile: profile) }
                console.selectSession(session)
                await console.openTable(schema: schema, table: table, on: session)
                return
            }
            await console.openTable(schema: schema, table: table)
        }
    }

    /// Puts a statement an MCP client ran into a console on the same connection, without
    /// running it.
    func openInConsole(_ activity: MCPActivity) {
        guard activity.isStatement, let profile = activity.profileID.flatMap({ connections.profile(id: $0) }) else { return }
        console.addTab(boundTo: ensureSession(profile: profile))
        console.activeTab?.sql = activity.detail
    }

    /// The engine a statement was written for, to colour it by.
    func dialect(ofProfile id: UUID?) -> SQLSyntax? {
        id.flatMap { connections.profile(id: $0) }?.kind.dialect.syntax
    }

    func addRowToActiveTab() {
        guard let tab = console.activeTab else { return }
        console.addInsertRow(tab)
    }

    /// ⌘F does something in every tab — either the text find bar or the grid's row
    /// filter — so the item stays enabled whenever a tab is open and
    /// `performFind` picks the target.
    var canFind: Bool { console.activeTab != nil }

    /// Whether the grid's row filter is what ⌘F should reach for. A result shown
    /// as a single JSON document has no grid, and the find bar lives on the grid.
    private var canFilterRows: Bool {
        guard let tab = console.activeTab, tab.result != nil else { return false }
        return tab.jsonDocument() == nil
    }

    /// ⌘F — targeted like every other macOS find: whatever text view has focus
    /// (the query editor, a value being viewed) gets the standard find bar, and
    /// only outside one does the command mean "filter the rows of the result".
    /// The two aren't interchangeable: the bar finds *inside a text*, the filter
    /// hides non-matching *rows of the fetched result*.
    func performFind() {
        if let textView = focusedFindableTextView() {
            let sender = NSMenuItem()
            sender.tag = NSTextFinder.Action.showFindInterface.rawValue
            textView.performTextFinderAction(sender)
            return
        }
        findInResults()
    }

    /// The first responder when it is one of our own find-capable text views. A
    /// cell being edited in the grid is excluded — that's the window's shared
    /// field editor, where ⌘F must still mean the row filter.
    private func focusedFindableTextView() -> NSTextView? {
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView,
              textView.usesFindBar, !textView.isFieldEditor else { return nil }
        return textView
    }

    /// Reveals the find bar over the active tab's results grid. A plan tree has no
    /// grid; flip it to the raw view so the bar has somewhere to be.
    func findInResults() {
        guard canFilterRows, let tab = console.activeTab else { return }
        if tab.currentPlan != nil { tab.showRawPlan = true }
        let wasVisible = tab.isSearchBarVisible
        tab.isSearchBarVisible = true
        // The sidebar's NSOutlineView keeps first responder until something takes it,
        // and its keyDown swallows plain keystrokes into the connection speed-search.
        // Resign it as the bar opens so the find field (focused on appear) is the only
        // responder left; without this, typing after ⌘F searches the connections list.
        if !wasVisible { NSApp.keyWindow?.makeFirstResponder(nil) }
    }

    /// Discards all pending edits/inserts/deletes on the active tab.
    func discardPendingChanges() {
        guard let tab = console.activeTab else { return }
        console.discardPending(tab)
    }

    /// Saves the active tab's result to a file the user picks.
    func exportResult(format: ResultExport.Format) {
        guard let tab = console.activeTab, tab.result != nil else { return }
        let panel = NSSavePanel()
        panel.directoryURL = ExportSettings.directory
        // Connection name in the base, so `orders` from staging and production
        // don't produce interchangeable files; ad-hoc results are just "query".
        let subject = tab.dataTable ?? "query"
        let base = tab.session.map { "\($0.name)_\(subject)" } ?? subject
        panel.nameFieldStringValue = ExportSettings.fileName(base: base, extension: format.fileExtension)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            if await console.export(tab, format: format, to: url), ExportSettings.revealAfterExport {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    var canExportResult: Bool { console.activeTab?.result != nil }

    // MARK: Export (pg_dump / mysqldump)

    let dumpRunner = DumpRunner()
    var exportSheet: DumpSheet?
    var importSheet: DumpSheet?
    /// Export/import of the connections themselves (`.tessera` files).
    var connectionTransfer: ConnectionTransfer?

    /// Pending structural change from the schema tree.
    var ddlOperation: DDLOperation?
    var currentEngine: DatabaseKind { console.engine ?? .postgres }

    func startDDL(_ operation: DDLOperation) { ddlOperation = operation }

    /// Applies a schema change and refreshes what it invalidated. A dropped table is
    /// deliberately not reloaded: there is nothing left to read, and an error where
    /// the stale grid used to be helps nobody.
    func runDDL(_ sql: String, for operation: DDLOperation) async -> String? {
        let affected = operation.removesTable
            ? nil
            : operation.table.map { (schema: operation.schema, name: $0) }
        return await console.runDDL(sql, affecting: affected)
    }

    func exportAllConnections() {
        connectionTransfer = .export
    }

    func importConnectionsFile() {
        if let transfer = ConnectionTransfer.pickImportFile() { connectionTransfer = transfer }
    }

    /// A `.tessera` file opened from Finder (double-click, drop on the Dock icon).
    func openExternal(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == ConnectionBundleFile.fileExtension
        else { return }
        connectionTransfer = .importFile(url)
    }

    /// The schema changed behind the session's back, by a tool rather than a statement.
    func refreshSchemaIfOpen(profileID: UUID) {
        guard let session = console.session(for: profileID), session.isReady else { return }
        Task { await session.refreshSchema() }
    }

    func importConnection(profileID: UUID) {
        // Import needs the same connection details as export.
        present(ExportTarget(profileID: profileID)) { $0.importSheet = $1 }
    }

    /// Whole database — from the connection's Export… or the database node.
    func exportConnection(profileID: UUID) {
        present(ExportTarget(profileID: profileID)) { $0.exportSheet = $1 }
    }

    func exportSchema(profileID: UUID, schema: String) {
        present(ExportTarget(profileID: profileID, schemas: [schema])) { $0.exportSheet = $1 }
    }

    /// Dumps several schemas (all in the connection's current database) into one
    /// file — pg_dump takes a --schema flag per schema in a single invocation.
    func exportSchemas(profileID: UUID, schemas: [String]) {
        present(ExportTarget(profileID: profileID, schemas: schemas)) { $0.exportSheet = $1 }
    }

    func exportTable(profileID: UUID, schema: String, table: String) {
        present(ExportTarget(profileID: profileID, schemas: [schema], tables: [table])) { $0.exportSheet = $1 }
    }

    /// Dumps several tables (all in the same schema) into one file — pg_dump/mysqldump
    /// both already accept a list of tables in a single invocation.
    func exportTables(profileID: UUID, schema: String, tables: [String]) {
        present(ExportTarget(profileID: profileID, schemas: [schema], tables: tables)) { $0.exportSheet = $1 }
    }

    /// Dump/restore tools reach a tunnelled database only through the live tunnel, so
    /// such a connection is opened first; a failed connect shows on the session and
    /// the sheet stays closed. Direct connections present straight away.
    private func present(_ target: ExportTarget, _ show: @escaping (AppModel, DumpSheet) -> Void) {
        Task {
            if connections.profile(id: target.profileID)?.ssh != nil {
                guard await ensureSessionReady(profileID: target.profileID) != nil else { return }
            }
            do { show(self, DumpSheet(context: try await exportContext(for: target))) } catch {
                connections.secretsFailure = ConnectionsModel.keychainMessage(for: error)
            }
        }
    }

    /// Everything the export sheet needs, resolved from the live session when possible
    /// (so an SSH-tunnelled connection dumps through the local tunnel endpoint).
    func exportContext(for target: ExportTarget) async throws -> ExportContext? {
        guard let profile = connections.profile(id: target.profileID),
              !profile.kind.isFileBased, !profile.kind.isKeyValue else { return nil }   // no SQL dump
        let password = try await connections.secrets(for: profile).databasePassword
        let session = console.session(for: target.profileID)
        guard let endpoint = DumpTool.endpoint(for: profile, live: session?.endpoint) else { return nil }
        return ExportContext(
            kind: profile.kind,
            connectionName: profile.name,
            host: endpoint.host,
            port: endpoint.port,
            serverName: profile.host,
            tls: profile.tlsMode,
            isReadOnly: profile.isReadOnly,
            profileID: profile.id,
            user: profile.username,
            database: session?.database ?? profile.database,
            password: password,
            serverVersion: session?.serverVersion,
            schemas: target.schemas,
            tables: target.tables,
            tree: session?.schema)
    }

    func newConnection() {
        // No workspace by default: it lands at the loose top level, and the user can
        // drag it into a workspace if they want one.
        newConnectionParent = nil
        showingNewConnection = true
    }

    func editConnection(nodeID: UUID) {
        guard let profileID = connections.profileID(forNode: nodeID),
              let profile = connections.profile(id: profileID) else { return }
        withSecrets(of: profile) { app, secrets in
            app.editingProfile = profile
            app.editingSecrets = secrets
            app.showingEditConnection = true
        }
    }

    /// Opens a form that shows — and on saving writes back — the stored passwords. Without
    /// them it must not open: saving would replace them with the empty fields.
    private func withSecrets(of profile: ConnectionProfile, _ show: @escaping (AppModel, Secrets) -> Void) {
        Task {
            do { show(self, try await connections.secrets(for: profile)) } catch {
                connections.secretsFailure = ConnectionsModel.keychainMessage(for: error)
            }
        }
    }

    // MARK: Duplicate connection

    var showingDuplicateConnection = false
    var duplicatingProfile: ConnectionProfile?
    @ObservationIgnored var duplicatingSecrets = Secrets()
    /// Where the copy lands: the same container the original sits in.
    @ObservationIgnored private var duplicateParent: UUID?

    /// Opens the connection form prefilled with an existing connection (including
    /// its Keychain secrets). Saving — changed or not — creates a new connection
    /// next to the original.
    func duplicateConnection(nodeID: UUID) {
        guard let profileID = connections.profileID(forNode: nodeID),
              let profile = connections.profile(id: profileID) else { return }
        withSecrets(of: profile) { app, secrets in
            app.duplicatingProfile = profile
            app.duplicatingSecrets = secrets
            app.duplicateParent = app.connections.organizer.location(of: nodeID)?.parent
            app.showingDuplicateConnection = true
        }
    }

    func finishDuplicate(_ profile: ConnectionProfile, secrets: Secrets) {
        // The form carries the original's id (it was seeded from it) — the copy
        // needs its own, or it would share sessions and Keychain entries.
        var copy = profile
        copy.id = UUID()
        let nodeID = connections.addConnection(copy, secrets: secrets, into: duplicateParent)
        duplicateParent = nil
        duplicatingProfile = nil
        // Drops our reference to the password so it isn't reachable through the
        // model for the rest of the app's run. Not scrubbing — String contents
        // can't be zeroed in place; the Keychain remains the real store.
        duplicatingSecrets = Secrets()
        selection = nodeID
    }

    func focusEditor() { editorFocusRequests += 1 }

    /// The commands offered by the ⌘K palette (rebuilt each time it opens so the
    /// enabled flags reflect current state). Shortcuts mirror the menu bar.
    func paletteCommands() -> [PaletteCommand] {
        var commands: [PaletteCommand] = []
        func add(_ id: String, _ title: String, _ shortcut: String?, _ image: String,
                 enabled: Bool = true, _ action: @escaping () -> Void) {
            commands.append(PaletteCommand(id: id, title: title, shortcut: shortcut,
                                           systemImage: image, enabled: enabled, action: action))
        }
        add("run", String(localized: "Run Query"), "⌘↩", "play.fill", enabled: canRun) { self.runActiveQuery() }
        add("stop", String(localized: "Stop"), "⌘.", "stop.fill", enabled: isRunning) { self.stopActiveQuery() }
        add("new-tab", String(localized: "New Query Tab"), "⌘T", "plus.square") { self.newTab() }
        add("close-tab", String(localized: "Close Tab"), "⌘W", "xmark.square") { self.closeActiveTab() }
        add("new-connection", String(localized: "New Connection…"), "⇧⌘N", "point.3.connected.trianglepath.dotted") { self.newConnection() }
        add("search", String(localized: "Search Everywhere…"), "⇧⌘O", "magnifyingglass") { self.showingSpotlight = true }
        add("toggle-sidebar", String(localized: "Toggle Sidebar"), "⌘S", "sidebar.left") { self.toggleSidebar() }
        add("focus-editor", String(localized: "Focus Editor"), "⌘L", "text.cursor") { self.focusEditor() }
        add("format-sql", String(localized: "Format SQL"), "⇧⌘F", "text.alignleft",
            enabled: canFormat) { self.formatActiveQuery() }
        add("refresh", String(localized: "Refresh Schema"), "⌘R", "arrow.clockwise",
            enabled: isConnected) { self.refreshSchema() }
        add("compare", String(localized: "Compare Schemas…"), nil, "arrow.left.arrow.right") { self.openComparison() }
        add("history", String(localized: "Query History"), "⌘Y", "clock.arrow.circlepath") { self.showHistory() }
        add("open-sql", String(localized: "Open SQL File…"), "⌘O", "doc") { self.openSQLFile() }
        add("run-sql", String(localized: "Run SQL File…"), "⇧⌘R", "doc.badge.gearshape",
            enabled: isConnected) { self.runSQLFile() }
        add("add-row", String(localized: "Add Row"), "⌘N", "plus.rectangle",
            enabled: canEditRows) { self.addRowToActiveTab() }
        add("find", String(localized: "Find…"), "⌘F", "magnifyingglass",
            enabled: canFind) { self.performFind() }
        add("discard", String(localized: "Discard Pending Changes"), nil, "arrow.uturn.backward",
            enabled: hasPendingChanges) { self.discardPendingChanges() }
        add("export-csv", String(localized: "Export Result as CSV…"), nil, "tablecells",
            enabled: canExportResult) { self.exportResult(format: .csv) }
        add("export-json", String(localized: "Export Result as JSON…"), nil, "curlybraces",
            enabled: canExportResult) { self.exportResult(format: .json) }
        add("mcp", String(localized: "MCP Activity…"), nil, "sparkles") { self.console.openMCPActivity() }
        return commands
    }

    /// Loads a `.sql` file into a new console tab (bound to the active connection).
    func openSQLFile() {
        guard let (url, text) = pickSQLFile() else { return }
        loadFileIntoTab(url: url, text: text)
    }

    /// Loads a `.sql` file and runs every statement in it sequentially — asking first
    /// if the script contains destructive statements, exactly as typing them would.
    func runSQLFile() {
        guard let (url, text) = pickSQLFile() else { return }
        guard let tab = loadFileIntoTab(url: url, text: text) else { return }
        whenConnected(tab) { [weak self] in
            guard let self else { return }
            // Through the engine's pipeline, not the SQL scan directly: a file of
            // Redis commands must get the FLUSH confirmation too.
            let pipeline = console.pipeline(for: tab)
            let statements = pipeline.scriptStatements(in: tab.sql)
            confirming(tab, warnings: statements.flatMap { pipeline.safetyWarnings(in: $0) },
                       writes: statements.contains(where: pipeline.mayWrite)) { [console] in
                tab.task = Task { await console.runScript(tab) }
            }
        }
    }

    private func pickSQLFile() -> (URL, String)? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        var types: [UTType] = [.plainText]
        if let sql = UTType(filenameExtension: "sql") { types.insert(sql, at: 0) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return (url, try SQLFileText.decode(Data(contentsOf: url)))
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    @discardableResult
    private func loadFileIntoTab(url: URL, text: String) -> QueryTab? {
        console.addTab()
        guard let tab = console.activeTab else { return nil }
        tab.sql = text
        tab.title = url.lastPathComponent
        return tab
    }

    func toggleSidebar() {
        withAnimation(.easeOut(duration: 0.16)) {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
        }
    }

    var currentHiddenSchemas: Set<String> {
        guard let id = console.currentProfileID else { return [] }
        return connections.hiddenSchemas(for: id)
    }

    func toggleSchema(_ name: String) {
        guard let id = console.currentProfileID else { return }
        connections.toggleSchema(name, for: id)
    }
}
