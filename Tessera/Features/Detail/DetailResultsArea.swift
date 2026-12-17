import SwiftUI
import DBKit

/// The results region below the toolbar: an error/success banner, the results
/// grid (optionally wrapped in the EXPLAIN plan view), the ⌘F find bar, and the
/// empty state.
struct DetailResultsArea: View {
    @Bindable var model: QueryConsoleModel
    /// The pane's active tab whose results this area shows.
    var tab: QueryTab
    /// The pane's Run action — the same one behind the toolbar's Run/Refresh
    /// pill. Pull-to-refresh routes through it rather than calling
    /// `model.run` itself, so it inherits the parameter prompt, the
    /// destructive-SQL confirmation, and the per-kind refresh branching.
    var onRun: () -> Void = {}
    /// Grid row density; shared via `tessera.gridDensity` with the status bar and
    /// the Appearance settings tab.
    @AppStorage("tessera.gridDensity") private var gridComfortable = false
    @FocusState private var searchFieldFocused: Bool

    var body: some View {
        if tab.result != nil || tab.errorMessage != nil {
            // Error (red) and success (green) share the same banner at the top; a
            // row-returning result shows its grid below, keeping any prior grid on error.
            VStack(spacing: 0) {
                if let message = tab.errorMessage {
                    feedbackBanner(message, .error)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    Divider()
                } else if let notice = tab.notice {
                    feedbackBanner(notice, .notice)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    Divider()
                } else if let result = tab.result, result.columns.isEmpty, !result.returnsRows {
                    // A command with no result set (UPDATE/INSERT/DELETE/DDL).
                    feedbackBanner(successText(tab, result), .success)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    Divider()
                }
                if let result = tab.result, !result.columns.isEmpty {
                    if let document = tab.jsonDocument() {
                        JSONValueView(column: result.columns[0],
                                      raw: document.raw, formatted: document.formatted)
                            // The grid owns `inspected`; with no grid on screen the
                            // panel below would keep showing a cell from whatever
                            // command ran before this one.
                            .onAppear { tab.inspected = nil }
                            .onChange(of: tab.resultVersion) { _, _ in tab.inspected = nil }
                    } else if tab.currentPlan != nil, let session = tab.session {
                        PlanResultView(tab: tab, engine: session.engine) {
                            resultsGrid(tab, result: result)
                        }
                        // Tie the parse cache to the tab — two tabs at the same
                        // resultVersion must not share a cached plan.
                        .id(tab.id)
                    } else {
                        resultsGrid(tab, result: result)
                    }
                } else if let result = tab.result, result.returnsRows, tab.errorMessage == nil {
                    // A row-returning query that matched nothing, whose columns the
                    // driver couldn't report (MySQL zero-row SELECT with a projection
                    // we can't resolve): make "0 rows" unmistakable.
                    emptyResults
                } else {
                    Spacer(minLength: 0)
                }
            }
            .animation(.snappy(duration: 0.2), value: tab.errorMessage != nil)
            .animation(.snappy(duration: 0.2), value: tab.notice != nil)
        } else if tab.isRunning || tab.session?.isConnecting == true {
            // A first run (opening a table, or Run with no prior result) is in
            // flight — show progress rather than the "No results" empty state,
            // which reads as "this query returned nothing". A tab opened from search
            // exists before its connection does, so say which step it is on.
            VStack(spacing: 12) {
                ProgressView()
                if let session = tab.session, session.isConnecting {
                    Text("Connecting to \(session.name)…").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Loading…").font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView("No results", systemImage: "tablecells",
                                   description: tab.kind == .console
                                       ? Text("Press Run to execute the query.")
                                       : Text("Press Refresh to load the data."))
        }
    }

    private func resultsGrid(_ tab: QueryTab, result: QueryResult) -> some View {
        ResultsTableView(
            tab: tab,
            onSort: { column in
                Task { await model.sortByColumn(tab, column: column) }
            },
            onFollowForeignKey: { target, clause in
                Task {
                    await model.openReferencedTable(schema: target.schema,
                                                    table: target.table,
                                                    where: clause)
                }
            },
            // Key browser: double-click opens the key in a console tab with its
            // type-appropriate read command.
            onOpenRow: tab.kind == .redisKeys ? { row in
                guard let rows = tab.result?.rows, row < rows.count,
                      let key = rows[row].first?.text else { return false }
                let type = rows[row].count > 1 ? (rows[row][1].text ?? "string") : "string"
                Task { await model.openRedisKey(key, type: type, on: tab.session) }
                return true
            } : nil,
            // ⌫ in the key browser DELETEs on the server (behind a confirmation).
            onDeleteExternalRows: tab.kind == .redisKeys ? { rows in
                let keys = rows.compactMap { row -> String? in
                    guard let cells = tab.result?.rows, row < cells.count else { return nil }
                    return cells[row].first?.text
                }
                guard !keys.isEmpty else { return false }
                Task { await model.deleteRedisKeys(keys, in: tab) }
                return true
            } : nil,
            onDiscardPending: { model.discardPending(tab) },
            onFocus: { model.activate(tab) },
            rowHeight: gridComfortable ? 24 : 18,
            // Pull past the top edge does exactly what the Run/Refresh pill does.
            // Staged edits block it: to the pill they mean "commit", and a stray
            // drag must not be able to write to the database.
            onPullToRefresh: {
                guard !tab.isRunning, !tab.hasEdits, tab.session != nil else { return }
                model.activate(tab)
                onRun()
            })
        .overlay(alignment: .topTrailing) {
            if tab.isSearchBarVisible {
                findBar(tab, result: result)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay(alignment: .top) {
            // A re-run over an existing result (sort, reload, load more) keeps the
            // grid on screen — a clean floating pill with a Stop. Readable text on
            // material with a soft shadow so it's clearly present without shouting.
            if tab.isRunning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).tint(.white)
                    Text("Loading…")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                    Button {
                        model.cancel(tab)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help("Stop loading")
                }
                .padding(.vertical, 7)
                .padding(.horizontal, 14)
                .background(Color.black.opacity(0.72), in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        // Headers stay visible; the standard empty state over the empty body makes a
        // 0-row result obvious instead of reading as "not run yet". A freshly added
        // insert row lives in `pendingInserts`, not `result.rows`, so don't cover it.
        .overlay {
            if result.rows.isEmpty, tab.pendingInserts.isEmpty, !tab.isRunning {
                emptyResults
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.2), value: tab.isSearchBarVisible)
        .animation(.snappy(duration: 0.15), value: tab.isRunning)
        .animation(.snappy(duration: 0.2), value: result.rows.isEmpty)
        .animation(.snappy(duration: 0.2), value: tab.pendingInserts.isEmpty)
    }

    /// The empty state for a row-returning query that matched nothing — the same
    /// `ContentUnavailableView` look as the "not run yet" state, just a different
    /// description, so the two read as one family. Used both full-area (columns
    /// unknown) and floated over a grid that has headers but no rows.
    private var emptyResults: some View {
        ContentUnavailableView("No results", systemImage: "tablecells",
                               description: Text("The query matched 0 rows."))
    }

    /// ⌘F find bar: filters the grid to rows containing the text, client-side, without
    /// re-running the query. Escape clears the filter and hides the bar again.
    private func findBar(_ tab: QueryTab, result: QueryResult) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find in results", text: Binding(
                get: { tab.searchQuery },
                set: { tab.searchQuery = $0 }
            ))
            .textFieldStyle(.plain)
            .focused($searchFieldFocused)
            .frame(width: 160)
            if !tab.searchQuery.isEmpty {
                Text("\(tab.matchingRowIndices()?.count ?? 0) of \(result.rows.count) rows")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            Button {
                tab.clearSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .onExitCommand { tab.clearSearch() }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
        .shadow(radius: 3, y: 1)
        .padding(8)
        // Deferred: the bar animates in, so its field isn't in the window yet on the
        // first pass — requesting focus a tick later survives the insert transition.
        .onAppear { DispatchQueue.main.async { searchFieldFocused = true } }
    }

    private func successText(_ tab: QueryTab, _ result: QueryResult) -> String {
        var parts = [String(localized: "Query executed")]
        if let affected = result.rowsAffected {
            // The same wording as the status bar, so each language keeps its own plurals.
            parts.append(String(AttributedString(
                localized: "^[\(affected) row](inflect: true) affected").characters))
        }
        if let ms = tab.elapsedMS { parts.append("\(ms) ms") }
        return parts.joined(separator: " · ")
    }

    private enum Feedback {
        case error, notice, success

        var color: Color {
            switch self {
            case .error: .red
            case .notice: .orange
            case .success: .green
            }
        }
    }

    /// Result feedback banner: red for an error, orange for something to know about a
    /// run that went through, green for a successful command.
    private func feedbackBanner(_ message: String, _ kind: Feedback) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: kind == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(kind.color)
                .contentTransition(.symbolEffect(.replace))
                // Keyed on the text, not on `isError`: the banner is already on
                // screen for a second failure in a row, so without this the only
                // thing that moves is wording you may not be looking at.
                .symbolEffect(.bounce, value: message)
            // As tall as the message needs, until it would push the results away.
            ScrollView(.vertical) {
                Text(message)
                    .font(kind == .error ? .callout.monospaced() : .callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 140)
            .fixedSize(horizontal: false, vertical: true)
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(kind.color.opacity(0.12))
    }
}
