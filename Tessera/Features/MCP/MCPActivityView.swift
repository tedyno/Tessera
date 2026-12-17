import DBKit
import SwiftUI

/// What the activity needs to know of the app.
struct MCPActivitySource {
    let audit: MCPAuditLog
    let approvals: MCPApprovals
    var isServerRunning: Bool
    var serverError: String?
    /// The connection's name, with where it lives if others share it.
    var name: (UUID) -> String?
    /// Where a connection lives, name included.
    var path: (UUID) -> [String]?
    var syntax: (UUID?) -> SQLSyntax?
    var open: () -> Void
    var openInConsole: (MCPActivity) -> Void
}

/// What MCP clients are running and have run, statement by statement, as it happens.
struct MCPActivityView: View {
    let tab: QueryTab
    let source: MCPActivitySource

    @State private var search = ""
    @State private var writesOnly = false
    @State private var expanded: Set<UUID> = []

    var body: some View {
        let entries = source.audit.log.entries(matching: search, writesOnly: writesOnly)
        VStack(spacing: 0) {
            TabToolbar(name: tab.title, systemImage: tab.kind.icon) {
                if source.approvals.isLettingThrough {
                    Button { source.approvals.revokeAutoApprovals() } label: { Label("Ask Again", systemImage: "hand.raised") }
                        .buttonStyle(.glassPill)
                        .help("You allowed a connection for 5 minutes. Click to be asked about every request again.")
                }
                serverStatus
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter", text: $search).textFieldStyle(.plain).frame(width: 180)
                }
                .font(.caption)
                .pillChrome()
                Toggle("Writes only", isOn: $writesOnly).toggleStyle(.checkbox).font(.caption).fixedSize()
                Button { source.audit.clear() } label: { Label("Clear", systemImage: "trash") }
                    .buttonStyle(.glassPill)
                    .disabled(source.audit.log.entries.allSatisfy(\.isActive))
                    .help("Clears what has finished. The list is never saved to disk.")
            }
            Divider()
            if source.audit.log.entries.isEmpty {
                ContentUnavailableView {
                    Label("No MCP activity", systemImage: "sparkles")
                } description: {
                    Text(source.isServerRunning
                         ? "Every query an MCP client runs shows up here the moment it starts."
                         : "The MCP server is off. Turn it on in Settings.")
                }
            } else if entries.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                List(entries) { entry in
                    MCPActivityRow(entry: entry, path: entry.profileID.flatMap(source.path),
                                   syntax: source.syntax(entry.profileID),
                                   isExpanded: Binding(get: { expanded.contains(entry.id) },
                                                       set: { if $0 { expanded.insert(entry.id) } else { expanded.remove(entry.id) } }),
                                   onOpen: { source.openInConsole(entry) })
                }
                .scrollContentBackground(.hidden)
                .animation(.snappy(duration: 0.2), value: entries.map(\.id))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var serverStatus: some View {
        if let error = source.serverError {
            Label { Text(verbatim: error) } icon: { Image(systemName: "exclamationmark.triangle") }
                .font(.caption).foregroundStyle(.red)
        } else if source.isServerRunning {
            Label("Listening on 127.0.0.1:\(String(MCPSettings.port))", systemImage: "dot.radiowaves.left.and.right")
                .font(.caption).foregroundStyle(.green)
        } else {
            Label("Server off — enable it in Settings", systemImage: "moon.zzz")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct MCPActivityRow: View {
    let entry: MCPActivity
    let path: [String]?
    let syntax: SQLSyntax?
    @Binding var isExpanded: Bool
    let onOpen: () -> Void

    /// An import or a generated statement can run to megabytes.
    private static let collapsedLimit = 1_000, expandedLimit = 50_000
    private var isLong: Bool { entry.detail.utf16.count > 240 || entry.detail.contains { $0.isNewline } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                MCPActivityStateIcon(entry: entry).frame(width: 14)
                Text(verbatim: connection).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                tag(Text(verbatim: entry.tool), .secondary)
                if entry.isWrite { tag(Text("write"), .orange) }
                if entry.isWrite, entry.isUnattended {
                    tag(Text("without asking"), .orange).help("The connection is set to allow writes without approval, or you allowed it for 5 minutes.")
                }
                Text(verbatim: entry.client).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                if entry.isStatement {
                    Button(action: onOpen) { Label("Open in Console", systemImage: "terminal").labelStyle(.iconOnly) }
                        .buttonStyle(.borderless)
                        .help("Open in a console without running it")
                }
                Button(action: copy) { Label("Copy", systemImage: "doc.on.doc").labelStyle(.iconOnly) }
                    .buttonStyle(.borderless)
                    .help("Copy")
                Text(entry.requestedAt, format: .dateTime.hour().minute().second())
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(statement)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(isExpanded ? nil : 3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 10) {
                MCPActivityStatus(entry: entry)
                if isLong {
                    Button(isExpanded ? "Show Less" : "Show All") { isExpanded.toggle() }.buttonStyle(.link)
                }
            }
            .font(.caption)
        }
        .padding(.vertical, 5)
        .contextMenu {
            if entry.isStatement { Button("Open in Console", action: onOpen) }
            Button("Copy", action: copy)
        }
    }

    private var connection: String {
        path?.joined(separator: ConnectionPlace.separator) ?? entry.connection
    }

    private func tag(_ text: Text, _ color: Color) -> some View {
        text.font(.caption2)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(color.opacity(0.18), in: Capsule())
            .fixedSize()
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(entry.detail, forType: .string)
    }

    private var statement: AttributedString {
        let limit = isExpanded ? Self.expandedLimit : Self.collapsedLimit
        let shown = entry.detail.count > limit ? entry.detail.prefix(limit) + "…" : entry.detail
        guard entry.isStatement, let syntax else { return AttributedString(shown) }
        return SQLColors.coloured(shown, syntax: syntax)
    }
}

/// How a request stands, in words.
struct MCPActivityStatus: View {
    let entry: MCPActivity

    var body: some View {
        switch entry.state {
        case .awaitingApproval:
            Text("Waiting for your approval").foregroundStyle(.orange)
        case .running:
            HStack(spacing: 4) {
                Text("Running")
                if let startedAt = entry.startedAt { Text(startedAt, style: .timer).monospacedDigit() }
            }
        case .ended(let outcome):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                text(outcome).foregroundStyle(tint(outcome)).textSelection(.enabled)
                if let duration = entry.duration {
                    Text(Duration.seconds(duration), format: .units(allowed: [.minutes, .seconds, .milliseconds], width: .narrow))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }

    private func text(_ outcome: MCPActivity.Outcome) -> Text {
        switch outcome {
        case .rows(let count, isTruncated: false): Text("\(count) rows")
        case .rows(let count, isTruncated: true): Text("\(count) rows, cut off at the limit")
        case .affected(let count?): Text("^[\(count) row](inflect: true) affected")
        case .affected(nil), .done: Text("Done")
        case .file(let path, let rows?): Text("\(rows) rows written to \(path)")
        case .file(let path, nil): Text("Written to \(path)")
        case .failed(let message): Text(verbatim: message)
        case .refused(.declined): Text("You declined it")
        case .refused(.busy): Text("Not shown, another approval was open")
        case .refused(.timedOut): Text("Nobody answered in time")
        case .refused(.withdrawn): Text("The client gave up waiting")
        }
    }

    private func tint(_ outcome: MCPActivity.Outcome) -> Color {
        switch outcome {
        case .failed: .red
        case .refused: .orange
        default: .secondary
        }
    }
}

struct MCPActivityStateIcon: View {
    let entry: MCPActivity

    var body: some View {
        switch entry.state {
        case .awaitingApproval: Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        case .running: ProgressView().controlSize(.mini)
        case .ended(.failed): Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .ended(.refused): Image(systemName: "nosign").foregroundStyle(.orange)
        case .ended: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        }
    }
}

/// The status bar's line on MCP: the statement a client is running, or has just run, then
/// only a symbol. Absent while the server is off and nothing has happened.
struct MCPActivityIndicator: View {
    let source: MCPActivitySource
    /// Most queries are over before they can be read, so the last one stays for a while.
    @State private var faded: UUID?

    var body: some View {
        let log = source.audit.log
        if source.isServerRunning || !log.entries.isEmpty {
            Button(action: source.open) {
                if let entry = log.headline, entry.isActive || faded != entry.id {
                    HStack(spacing: 5) {
                        MCPActivityStateIcon(entry: entry).frame(width: 12)
                        Text(verbatim: "MCP · \(entry.profileID.flatMap(source.name) ?? entry.connection)").foregroundStyle(.secondary).truncationMode(.tail)
                        Text(verbatim: SQLBatch.label(for: entry.detail, limit: 80)).truncationMode(.tail)
                        if log.activeCount > 1 {
                            Text(verbatim: "+\(log.activeCount - 1)").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    // Stands out only while something is going on.
                    .background(highlight(entry), in: Capsule())
                    .frame(maxWidth: 420, alignment: .trailing)
                } else {
                    Label { Text(verbatim: "MCP") } icon: { Image(systemName: "sparkles") }
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help("Show the queries MCP clients run")
            .accessibilityLabel("MCP Activity")
            .task(id: log.headline.map { "\($0.id)\($0.isActive)" }) {
                guard let entry = log.headline, !entry.isActive, faded != entry.id else { return }
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { faded = entry.id }
            }
        }
    }

    private func highlight(_ entry: MCPActivity) -> Color {
        switch entry.state {
        case .awaitingApproval: .orange.opacity(0.3)
        case .running: .accentColor.opacity(0.25)
        case .ended: .clear
        }
    }
}
