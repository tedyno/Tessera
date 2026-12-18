import Foundation
import DBKit

// `EditSource` now lives in TesseraCore (DBKit) next to the pure `RowEditSQL`
// statement generation it feeds, so the edit-to-SQL logic is unit-testable.

/// The cell shown in the value inspector when exactly one cell is selected.
struct InspectedCell: Equatable {
    var column: String
    var typeName: String
    /// nil means SQL NULL (distinct from an empty string).
    var value: String?
}

/// A new row queued for insertion. `values` holds only the columns the user set, to NULL
/// included; unset (and auto-increment) columns are left to the database.
struct PendingInsert: Identifiable, Equatable {
    let id = UUID()
    var values: [String: Cell] = [:]
}

/// One revertible entry shown in the pending-changes panel (one per row).
struct PendingChange: Identifiable {
    enum Target: Equatable {
        /// One statement may cover several rows (same change-set → one
        /// `WHERE pk IN (…)`); discarding reverts them together.
        case update(rows: [Int])
        case delete(rows: [Int])
        case insert(id: UUID)
    }
    let id: String
    let target: Target
    let statement: String
}

/// One query tab: its own editor text and result, sharing the connection's driver.
@MainActor
@Observable
final class QueryTab: Identifiable {
    /// A tab is a SQL console (editor + result), a data view opened from the
    /// schema tree (grid + filter + pagination, no SQL editor), an ER diagram of
    /// one schema (canvas, no SQL at all), or a comparison of two schemas.
    enum Kind: Equatable {
        case console, data, diagram, comparison
        /// What MCP clients are running; belongs to no connection.
        case mcpActivity
        /// Redis key browser: SCAN pattern + paged key list (no SQL editor).
        case redisKeys

        /// The SF Symbol for this kind — one source of truth so the tab chip and
        /// the toolbar header always show the same icon.
        var icon: String {
            switch self {
            case .console: "terminal"
            case .data: "tablecells"
            case .diagram: "point.3.connected.trianglepath.dotted"
            case .comparison: "arrow.left.arrow.right"
            case .mcpActivity: "sparkles"
            case .redisKeys: "key"
            }
        }

        /// Whether the tab runs something whose rows land in a grid.
        var hasResults: Bool {
            switch self {
            case .console, .data, .redisKeys: true
            case .diagram, .comparison, .mcpActivity: false
            }
        }
    }

    // MARK: Redis key browser

    /// SCAN MATCH pattern the browser filters by (empty = `*`). Bound to the
    /// toolbar field, so it changes per keystroke — the running scan snapshots
    /// it into `redisActivePattern` on submit.
    var redisPattern = ""
    /// The pattern the current scan started with. "Load more" continues with
    /// this one, so a half-typed new pattern can't splice a different filter
    /// into the pages already shown.
    var redisActivePattern = ""
    /// SCAN cursor for the next page; "0" = the scan is complete.
    var redisCursor = "0"

    /// Increment for infinite scroll / "Load more" — how many extra rows each
    /// auto-fetch pulls.
    static let pageSize = 200
    /// Safety ceiling on a data view's Limit, so an accidental huge value can't
    /// pull enough rows to exhaust memory. Explicit limits below this are honored.
    static let maxPageLimit = 1_000_000
    /// The starting Limit for a freshly opened data view: the "Default row limit"
    /// setting, clamped to the ceiling. The setting's `0` means "no console cap" —
    /// a table view can't show zero rows, so it falls back to a sensible page and
    /// relies on infinite scroll for the rest.
    static var defaultPageLimit: Int {
        let setting = ExportSettings.maxRows
        return setting > 0 ? min(setting, maxPageLimit) : pageSize * 5
    }
    /// Clamps a user-entered Limit to `1...maxPageLimit`.
    static func clampedPageLimit(_ value: Int) -> Int { min(max(1, value), maxPageLimit) }

    let id = UUID()
    var title: String
    var sql: String

    /// The live connection this tab runs against. Tabs from different connections
    /// coexist, each querying its own database.
    var session: ConnectionSession?

    var kind: Kind = .console
    /// ER-diagram state (only used when `kind == .diagram`).
    var diagram: DiagramModel?
    /// Only used when `kind == .comparison`.
    var comparison: SchemaComparisonModel?
    /// The comparison a console's script came from, to get back to.
    var comparisonTabID: UUID?
    /// Data-view source table and paging state (only used when `kind == .data`).
    var dataSchema: String?
    var dataTable: String?
    var filterWhere = ""
    var pageLimit = QueryTab.defaultPageLimit
    /// Total row count for the current filter (`SELECT count(*)`), if known.
    var totalRows: Int?
    var result: QueryResult?
    /// The statement `result` came from, as the user ran it. Saving, sorting and
    /// exporting repeat this one, whatever the editor says by then.
    var resultSQL: String?
    /// Which database `result` came from (`ConnectionSession.origin`).
    var resultOrigin: String?
    /// Bumped whenever a fresh result replaces the old one (new query, sort, filter,
    /// page). Lets the grid reset cell selection only on genuinely new data, not on
    /// the re-renders that follow an in-place cell edit.
    var resultVersion = 0
    var elapsedMS: Int?
    var isRunning = false
    /// Whether more rows exist beyond what's loaded — drives "Load more" and the
    /// infinite-scroll auto-fetch. Set from the last fetch's truncation.
    var hasMoreRows = false
    var errorMessage: String?
    /// Something the user should know about a run that otherwise went through.
    var notice: String?
    /// Summary after running a multi-statement script (e.g. "Executed 12 statements").
    var scriptSummary: String?

    /// Steps of the last selection run, in order. Empty for an ordinary single-query
    /// run, which is what keeps the grid unchanged for everyone not using this.
    var batch: [SQLBatchStep] = []
    /// Which step the grid is currently showing. Kept as a number rather than an
    /// index so it survives the list being rebuilt mid-run.
    var batchSelection: Int?

    var isBatch: Bool { batch.count > 1 }

    var selectedBatchStep: SQLBatchStep? {
        guard let batchSelection else { return nil }
        return batch.first { $0.number == batchSelection }
    }

    /// Clears any batch state. Called wherever a single result replaces the list, so
    /// a stale step list can never sit above an unrelated grid.
    func clearBatch() {
        batch = []
        batchSelection = nil
    }

    /// The running `SELECT count(*)`; a newer one replaces it.
    @ObservationIgnored var countTask: Task<Int?, Never>?
    /// A console statement changed the schema and the tree doesn't show it yet.
    @ObservationIgnored var hasChangedSchema = false

    /// Set when the result maps to a single table with a primary key; enables
    /// editing. `edits` holds pending, unsaved cell changes: row → column → value,
    /// where an inner `nil` value means "set to SQL NULL" (distinct from removing
    /// the entry, which reverts the cell — use `updateValue(nil,…)` to set NULL,
    /// since plain subscript assignment of nil removes the key).
    var editSource: EditSource?
    var edits: [Int: [String: String?]] = [:]
    /// Row indices marked for deletion (Backspace on a selected row).
    var pendingDeletes: Set<Int> = []
    /// New rows queued for insertion, rendered below the fetched rows.
    var pendingInserts: [PendingInsert] = []

    var hasEdits: Bool { !edits.isEmpty || !pendingDeletes.isEmpty || !pendingInserts.isEmpty }
    var isEditable: Bool { editSource != nil }

    /// True when a result with columns is on screen but can't be edited in place
    /// because it isn't a single-table SELECT (a join/aggregate). Drives the
    /// status-bar hint that explains why editing is unavailable — otherwise a
    /// double-click that does nothing looks like a bug. A DML result (no columns)
    /// has no grid to edit.
    var resultIsReadOnly: Bool {
        guard let result else { return false }
        return editSource == nil && !result.columns.isEmpty
    }

    /// One undoable step of the grid's pending-change state. Row indices inside are
    /// only valid against the result they were captured on, so the history is
    /// cleared whenever a fresh result replaces it.
    private struct GridEditState {
        var edits: [Int: [String: String?]]
        var pendingDeletes: Set<Int>
        var pendingInserts: [PendingInsert]
    }
    private var undoStack: [GridEditState] = []
    private var redoStack: [GridEditState] = []

    var canUndoEdits: Bool { !undoStack.isEmpty }
    var canRedoEdits: Bool { !redoStack.isEmpty }

    /// Call before any mutation of edits/deletes/inserts.
    func captureEditSnapshot() {
        undoStack.append(GridEditState(edits: edits, pendingDeletes: pendingDeletes,
                                       pendingInserts: pendingInserts))
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func undoEdits() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(GridEditState(edits: edits, pendingDeletes: pendingDeletes,
                                       pendingInserts: pendingInserts))
        apply(previous)
    }

    func redoEdits() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(GridEditState(edits: edits, pendingDeletes: pendingDeletes,
                                       pendingInserts: pendingInserts))
        apply(next)
    }

    func clearEditHistory() {
        undoStack.removeAll()
        redoStack.removeAll()
    }

    /// Rolls back to the last snapshot without pushing the current state onto the
    /// redo stack — for cancelling a live-preview session, whose half-typed state
    /// must not be resurrectable via redo.
    func revertLastSnapshot() {
        guard let previous = undoStack.popLast() else { return }
        apply(previous)
    }

    private func apply(_ state: GridEditState) {
        edits = state.edits
        pendingDeletes = state.pendingDeletes
        pendingInserts = state.pendingInserts
    }

    /// One column of a multi-column server-side sort.
    struct SortKey: Equatable, Hashable, Sendable {
        var column: String
        var ascending: Bool
    }

    /// Active header sort on a full-table view (empty = unsorted), in priority
    /// order: the first key is the primary sort, the next breaks its ties, and so
    /// on. Clicking a header cycles that column ascending → descending → off, and a
    /// column not yet in the list is appended as the next-lowest priority.
    var sortOrder: [SortKey] = []

    /// Client-side header sort of an arbitrary query result: a display-order
    /// permutation of the fetched rows, no re-query. Column index into
    /// `result.columns`; the same click cycle as the server-side sort.
    var localSortColumn: Int?
    var localSortAscending = true

    /// Local per-column value filters (header right-click): column name →
    /// allowed raw values (nil = NULL). Rows are hidden client-side; empty
    /// dictionary means no filtering.
    var localValueFilters: [String: Set<String?>] = [:]

    /// ⌘F row filter over the current result: hides non-matching rows client-side,
    /// without re-running the query. Empty = no filter. Escape clears it.
    var searchQuery = ""
    var isSearchBarVisible = false

    /// Memoizes the last ⌘F scan. The scan is O(rows × cols) with locale-aware
    /// substring matching and is read on every keystroke (status bar *and* grid),
    /// so recomputing it per render stalls large results. Keyed on the query text
    /// and the result identity (`resultVersion`); editing is parked whenever a
    /// filter is active, so pending `edits` can't drift the result underneath a
    /// cached entry.
    @ObservationIgnored private var matchingRowsCache: (query: String, version: Int, rows: [Int])?

    /// Data-row indices matching `searchQuery` (checked case-insensitively against
    /// fetched cells and any pending edit); nil when there's no active filter.
    func matchingRowIndices() -> [Int]? {
        guard !searchQuery.isEmpty, let result else { return nil }
        if let cache = matchingRowsCache, cache.query == searchQuery, cache.version == resultVersion {
            return cache.rows
        }
        let indices = GridDisplay.searchMatches(rows: result.rows, query: searchQuery, edits: edits)
        matchingRowsCache = (searchQuery, resultVersion, indices)
        return indices
    }

    func clearSearch() {
        searchQuery = ""
        isSearchBarVisible = false
    }

    /// Memoizes the JSON-document rendering. Formatting tokenizes the whole value
    /// and builds a second copy of it, and the answer is read from `body` on every
    /// render (a dragged resize handle, a running query, the inspector opening),
    /// so it is computed once per result. Keyed on `resultVersion` only — the
    /// document view is read-only, so pending `edits` can't drift underneath it.
    @ObservationIgnored private var jsonDocumentCache: (version: Int, value: (raw: String, formatted: String)?)?

    /// The result as one JSON value — its stored text and its canonical layout —
    /// or nil when the result is a table and belongs in the grid.
    func jsonDocument() -> (raw: String, formatted: String)? {
        guard let result else { return nil }
        if let cache = jsonDocumentCache, cache.version == resultVersion { return cache.value }
        let value: (raw: String, formatted: String)?
        if let formatted = JSONText.loneDocument(in: result), let raw = result.rows.first?.first?.text {
            value = (raw, formatted)
        } else {
            value = nil
        }
        jsonDocumentCache = (resultVersion, value)
        return value
    }

    /// The explain request a result should be interpreted against. Armed by
    /// `explainActiveQuery` before dispatching; `run()` promotes it to
    /// `currentPlan` only when the executed SQL matches exactly, so a cancelled
    /// destructive-confirm or an interleaved normal run can never mislabel an
    /// ordinary result as a plan.
    struct PlanExpectation: Equatable {
        var sql: String
        var format: ExplainPlanFormat
        var analyze: Bool
    }
    var expectedPlan: PlanExpectation?
    var currentPlan: PlanExpectation?
    /// User flipped the plan view's Tree/Raw toggle to the raw server output.
    var showRawPlan = false

    /// Caret offset in the editor, used to run the statement under the cursor.
    var cursorPosition = 0
    /// Length of the editor selection at `cursorPosition`, in UTF-16 units. Zero
    /// means a plain caret, and ⌘↩ falls back to the statement under it.
    var selectionLength = 0

    /// Set by Format SQL; the editor showing this tab lays out its text (as one undoable
    /// edit) and clears it. A flag on the tab rather than a counter, so a pane's editor,
    /// reused across tabs, can't mistake another tab's count for a fresh request.
    var formatRequested = false

    /// What the user highlighted, as the editor counts it.
    var selectedRange: NSRange { NSRange(location: cursorPosition, length: selectionLength) }
    /// Set to scroll the results grid to a column by name after a query runs.
    var scrollToColumn: String?

    /// The single selected cell mirrored for the value inspector (nil = no single
    /// selection). Set by the grid, read by the inspector panel.
    var inspected: InspectedCell?

    /// A cell opened in the multiline value-editor sheet — long JSON/text values
    /// are unwieldy in the single-line in-cell field. Set by the grid (⇧↩,
    /// context menu, or double-clicking a multiline value); presented by the
    /// detail view.
    var valueEditor: ValueEditorTarget?

    /// Seconds between automatic re-runs of this tab (nil = off).
    var autoRefreshInterval: TimeInterval?
    @ObservationIgnored var autoRefreshTask: Task<Void, Never>?

    /// True while a grid cell is being edited — auto-refresh must not replace the
    /// result mid-session, or the edit would commit against shifted row indices.
    var isEditingCell = false

    /// The in-flight run, so a Stop button can cancel it.
    @ObservationIgnored var task: Task<Void, Never>?
    /// What the tab is waiting for from its database, by whoever started it.
    @ObservationIgnored private var calls: [UUID: @Sendable () -> Void] = [:]

    /// Where this console stands with its transaction.
    var transaction: TransactionState { session?.transactions[id] ?? .none }

    /// Runs database work so that `stop` reaches it, wherever it was started from.
    func perform<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let call = Task { try await work() }
        let id = UUID()
        calls[id] = { call.cancel() }
        defer { calls[id] = nil }
        return try await withTaskCancellationHandler { try await call.value } onCancel: { call.cancel() }
    }

    /// Stops everything the tab runs. Cancelling ends the statement on the server too.
    func stop() {
        task?.cancel()
        for cancel in calls.values { cancel() }
    }

    /// Takes over a new result: whatever was pending belonged to the rows it replaces.
    func replaceResult(_ result: QueryResult?, sql: String?, editSource: EditSource?,
                       keepingSearch: Bool = false) {
        self.result = result
        resultSQL = sql
        resultOrigin = session?.origin
        self.editSource = editSource
        resultVersion &+= 1
        hasMoreRows = false
        showRawPlan = false
        scriptSummary = nil
        edits = [:]
        pendingDeletes = []
        pendingInserts = []
        clearEditHistory()
        // A stale ⌘F filter would silently block editing the new rows.
        if !keepingSearch { clearSearch() }
    }

    /// Everything memory-heavy a tab holds: the fetched rows and the buffers
    /// derived from them. Freeing a grid's worth of cells costs hundreds of
    /// milliseconds, so it is handed over as a `Sendable` value and released off
    /// the main actor rather than inside the close.
    struct Buffers: Sendable {
        fileprivate var result: QueryResult?
        fileprivate var batch: [SQLBatchStep]
        fileprivate var json: (raw: String, formatted: String)?
        fileprivate var matches: [Int]?
    }

    /// Takes the fetched rows out of the tab, leaving it empty. Only for a tab
    /// being closed — releasing the returned value is what actually frees the
    /// memory, and the caller does that off the main actor.
    func takeBuffers() -> Buffers {
        let buffers = Buffers(result: result, batch: batch,
                              json: jsonDocumentCache?.value, matches: matchingRowsCache?.rows)
        result = nil
        batch = []
        jsonDocumentCache = nil
        matchingRowsCache = nil
        return buffers
    }

    init(title: String, sql: String = "") {
        self.title = title
        self.sql = sql
    }

    /// An independent copy for opening the same content in a split pane. Carries
    /// the tab's definition and its current result snapshot so the new pane shows
    /// immediately, but starts with a clean edit/undo state and no in-flight work
    /// — it's a separate tab, not a shared one. `QueryResult` is a value type, so
    /// the shared snapshot diverges the moment either side reloads.
    func duplicated() -> QueryTab {
        let copy = QueryTab(title: title, sql: sql)
        copy.session = session
        copy.kind = kind
        copy.cursorPosition = cursorPosition
        copy.selectionLength = selectionLength
        copy.result = result
        copy.resultSQL = resultSQL
        copy.resultOrigin = resultOrigin
        copy.resultVersion = resultVersion
        copy.elapsedMS = elapsedMS
        copy.editSource = editSource
        copy.hasMoreRows = hasMoreRows

        switch kind {
        case .console:
            break
        case .redisKeys:
            copy.redisPattern = redisPattern
            // The active pattern travels with the cursor: without it the copy
            // would resume a mid-scan cursor as MATCH *, appending unfiltered
            // keys to a list the toolbar still presents as filtered.
            copy.redisActivePattern = redisActivePattern
            copy.redisCursor = redisCursor
            copy.totalRows = totalRows
        case .data:
            copy.dataSchema = dataSchema
            copy.dataTable = dataTable
            copy.filterWhere = filterWhere
            copy.pageLimit = pageLimit
            copy.totalRows = totalRows
            copy.sortOrder = sortOrder
        case .comparison:
            copy.comparison = comparison?.duplicated()
        case .mcpActivity:
            break
        case .diagram:
            if let diagram {
                let namespace = SchemaNamespace(name: diagram.schemaName, tables: diagram.entities)
                let fresh = DiagramModel(schemaName: diagram.schemaName, namespace: namespace,
                                         scope: diagram.scope)
                fresh.showOnlyConnected = diagram.showOnlyConnected
                fresh.showKeysOnly = diagram.showKeysOnly
                fresh.positions = diagram.positions   // preserve the user's arrangement
                copy.diagram = fresh
            }
        }
        return copy
    }

    /// Writes one value into one cell by data-row index (nil = SQL NULL),
    /// mirroring how the grid records a manual edit: insert rows update their
    /// pending values, fetched rows record an edit — dropped again when the
    /// value matches the fetched original.
    func setValue(_ value: String?, row: Int, columnName: String) {
        guard let result else { return }
        guard editSource?.autoIncrementColumns.contains(columnName) != true else { return }
        let fetchedCount = result.rows.count
        if row >= fetchedCount {
            let index = row - fetchedCount
            guard index < pendingInserts.count else { return }
            pendingInserts[index].values[columnName] = Cell(value)
            return
        }
        guard row >= 0, row < fetchedCount,
              let col = result.columns.firstIndex(where: { $0.name == columnName }) else { return }
        let cells = result.rows[row]
        let original = col < cells.count ? cells[col].text : nil
        edits[row] = RowEditSQL.applyingEdit(to: edits[row], column: columnName,
                                             newValue: value, original: original)
    }
}

/// A cell opened in the multiline value editor (`QueryTab.valueEditor`).
struct ValueEditorTarget: Identifiable, Equatable {
    let id = UUID()
    /// Data-row index (insert rows continue past the fetched rows).
    var row: Int
    var columnName: String
    var typeName: String
    /// Current value with pending edits applied; "" when NULL (`isNull` marks it).
    var text: String
    var isNull: Bool
    /// False on a read-only result — the sheet then only views the value.
    var isEditable: Bool
    /// On a pending-insert row an unset column means "database default", not
    /// NULL — the sheet labels the empty state accordingly.
    var isInsertRow: Bool
    /// The tab's `resultVersion` at open time; a save against a replaced result
    /// would target the wrong row and is dropped.
    var resultVersion: Int
}
