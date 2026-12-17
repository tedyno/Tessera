import DBKit
import SwiftUI

/// What a comparison tab asks of the app; the tab itself knows no connections.
struct ComparisonActions {
    /// Connections that can be compared with the given one.
    var options: (UUID?) -> [ConnectionOption]
    var choose: (_ profileID: UUID, _ isSource: Bool, QueryTab) -> Void
    var swap: (QueryTab) -> Void
    var compare: (QueryTab) -> Void
    /// The objects to write a script for, nil for all.
    var openScript: (QueryTab, Set<String>?) -> Void
}

/// Two connections' schemas side by side: what differs on the left, how on the right.
struct SchemaComparisonView: View {
    let tab: QueryTab
    @Bindable var model: SchemaComparisonModel
    var connections: [ConnectionOption]
    let actions: ComparisonActions

    @State private var picksSource = false
    @State private var picksTarget = false
    @State private var isNarrow = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 900 } action: { isNarrow = $0 }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        TabToolbar(name: tab.title, systemImage: QueryTab.Kind.comparison.icon) {
            // First, so that a narrow window doesn't scroll it out of sight.
            if tab.isRunning {
                Button { tab.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                    .buttonStyle(.glassPill)
            } else {
                Button { actions.compare(tab) } label: { Label("Compare", systemImage: "play.fill") }
                    .buttonStyle(.glassPillProminent)
                    .disabled(!model.isReadyToCompare)
            }
            side(isSource: true, isPresented: $picksSource)
            Button { actions.swap(tab) } label: {
                Label("Swap Source and Target", systemImage: "arrow.left.arrow.right").labelStyle(.iconOnly)
            }
            .buttonStyle(.glassPill)
            .disabled(model.sourceID == nil || model.targetID == nil || tab.isRunning)
            .help("Swap Source and Target")
            side(isSource: false, isPresented: $picksTarget)
            if let comparison = model.comparison, !comparison.objects.isEmpty {
                Button { actions.openScript(tab, nil) } label: { Label("Open Script", systemImage: "scroll") }
                    .buttonStyle(.glassPill)
                    .disabled(tab.isRunning)
                    .help("Opens the SQL that makes the target match the source in a new tab, without running it")
                Toggle("Ignore index and constraint names", isOn: $model.ignoresNames)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .fixedSize()
            }
        }
    }

    private func side(isSource: Bool, isPresented: Binding<Bool>) -> some View {
        let id = isSource ? model.sourceID : model.targetID
        let chosen = connections.first { $0.id == id }
        return HStack(spacing: 6) {
            Text(isSource ? "Source" : "Target").font(.caption).foregroundStyle(.secondary)
            Button { isPresented.wrappedValue = true } label: {
                Label {
                    if let chosen {
                        // The same name can sit in several workspaces and folders, and
                        // mixing them up here means a script for the wrong database.
                        HStack(spacing: 4) {
                            Text(verbatim: chosen.name)
                            if !chosen.path.isEmpty {
                                Text(verbatim: ConnectionPlace.shortened(chosen.path, limit: isNarrow ? 26 : 32)).foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("Choose…")
                    }
                } icon: { Image(systemName: "cylinder.split.1x2") }
            }
            .buttonStyle(.plain).fixedSize().controlSize(.small).pillChrome()
            .help(chosen.map { Text(verbatim: ($0.path + [$0.name]).joined(separator: ConnectionPlace.separator)) }
                  ?? Text(isSource ? "The connection whose schema is the model" : "The connection to bring in line with the source"))
            .popover(isPresented: isPresented, arrowEdge: .bottom) {
                ConnectionPickerPopover(
                    // The source is free to be anything; the target has to go with it.
                    options: actions.options(isSource ? nil : model.sourceID), currentID: id,
                    isPresented: isPresented, onSelect: { actions.choose($0, isSource, tab) })
            }
        }
        .fixedSize()
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if case .reading = model.phase {
            ProgressView("Reading both schemas…").controlSize(.small)
        } else if case .failed(let message) = model.phase {
            ContentUnavailableView {
                Label("The schemas could not be compared", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: message).textSelection(.enabled)
            } actions: {
                Button("Try Again") { actions.compare(tab) }
            }
        } else if let comparison = model.comparison {
            VStack(spacing: 0) {
                if let error = model.scriptError {
                    notice(Text(verbatim: error), systemImage: "exclamationmark.triangle.fill", style: .red)
                }
                if comparison.wordingMayDiffer, !comparison.objects.isEmpty {
                    notice(Text("The servers run different versions (\(comparison.source.serverVersion) and \(comparison.target.serverVersion)), so some definitions may differ in wording only."),
                           systemImage: "info.circle", style: .secondary)
                }
                if comparison.objects.isEmpty {
                    ContentUnavailableView {
                        Label("The schemas match", systemImage: "checkmark.circle")
                    } description: {
                        VStack(spacing: 4) {
                            Text("^[\(comparison.identicalCount) object](inflect: true) compared.")
                            Text(Self.scope)
                        }
                    }
                } else {
                    HStack(spacing: 0) {
                        list(comparison).frame(width: isNarrow ? 220 : 300)
                        Divider()
                        VStack(spacing: 0) { detail }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label("Compare two schemas", systemImage: QueryTab.Kind.comparison.icon)
            } description: {
                VStack(spacing: 4) {
                    Text("Choose a source and a target, then press Compare. Both databases are only read.")
                    Text(Self.scope)
                }
            }
        }
    }

    private static let scope: LocalizedStringKey =
        "Functions, triggers, privileges, comments, partitions and the order of columns are left out."

    private func notice(_ text: Text, systemImage: String, style: some ShapeStyle) -> some View {
        Label { text.textSelection(.enabled) } icon: { Image(systemName: systemImage) }
            .font(.caption)
            .foregroundStyle(style)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    // MARK: List

    private func list(_ comparison: SchemaComparison) -> some View {
        let objects = model.visibleObjects
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter", text: $model.filter).textFieldStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            Divider()
            List(selection: $model.selectedID) {
                section("Different", .different, objects)
                section("Only in source", .onlyInSource, objects)
                section("Only in target", .onlyInTarget, objects)
            }
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: String.self) { ids in
                Button("Open Script for This Object") { actions.openScript(tab, ids) }
                    .disabled(ids.isEmpty || tab.isRunning)
            }
            Divider()
            Text("^[\(comparison.identicalCount) identical object](inflect: true)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ change: SchemaComparison.Change,
                         _ objects: [SchemaComparison.Object]) -> some View {
        let matching = objects.filter { $0.change == change }
        if !matching.isEmpty {
            Section {
                ForEach(matching) { object in
                    HStack(spacing: 7) {
                        Image(systemName: object.kind.icon).foregroundStyle(.secondary).frame(width: 16)
                        Text(verbatim: object.title).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        if !object.items.isEmpty {
                            Text(verbatim: "\(object.items.count)").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tag(object.id)
                    .help(Text(verbatim: object.title))
                }
            } header: {
                HStack {
                    Text(title)
                    Spacer()
                    Text(verbatim: "\(matching.count)")
                }
                .foregroundStyle(change.tint)
            }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        if let object = model.selected {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: object.kind.icon).foregroundStyle(.secondary)
                    Text(verbatim: object.title).font(.headline).textSelection(.enabled)
                    Spacer()
                    Button { actions.openScript(tab, [object.id]) } label: { Label("Script", systemImage: "scroll") }
                        .buttonStyle(.glassPill)
                        .disabled(tab.isRunning)
                        .help("Open Script for This Object")
                }
                // Says once, and in sight while scrolling, which column is which.
                if object.change == .different {
                    HStack(spacing: ComparisonItemRow.gutter) {
                        columnHeading("Source", model.sourceID)
                        columnHeading("Target", model.targetID)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if object.change == .different {
                        // Lazy: a wide table can differ in hundreds of columns.
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(object.items) { ComparisonItemRow(item: $0) }
                        }
                    } else {
                        Text(object.change == .onlyInSource ? "Missing in the target" : "Missing in the source")
                            .foregroundStyle(object.change.tint)
                        DefinitionBox(text: object.outline.joined(separator: "\n"), tint: object.change.tint)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .id(object.id)
        } else {
            Text("Select an object to see how it differs").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func columnHeading(_ title: LocalizedStringKey, _ id: UUID?) -> some View {
        let chosen = connections.first { $0.id == id }
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Text(title).fontWeight(.semibold)
                if let chosen { Text(verbatim: chosen.name) }
            }
            .font(.callout)
            if let path = chosen?.path, !path.isEmpty {
                Text(verbatim: path.joined(separator: ConnectionPlace.separator))
                    .font(.caption).foregroundStyle(.secondary)
                    .help(path.joined(separator: ConnectionPlace.separator))
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One difference: what it is about, then both definitions beside each other.
private struct ComparisonItemRow: View {
    static let gutter: CGFloat = 8
    let item: SchemaComparison.Item

    var body: some View {
        let diff = WordingDiff(source: item.source ?? "", target: item.target ?? "")
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(item.kind.title).foregroundStyle(.secondary)
                if !item.name.isEmpty { Text(verbatim: item.name).fontWeight(.semibold).textSelection(.enabled) }
                ForEach(item.facets, id: \.self) { facet in
                    Text(facet.title)
                        .font(.caption2)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                }
                if item.isRenamed {
                    Text("Only the name differs").font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            HStack(alignment: .top, spacing: Self.gutter) {
                side(item.source, marks: diff.source)
                side(item.target, marks: diff.target)
            }
        }
    }

    private func side(_ text: String?, marks: [Range<String.Index>]) -> some View {
        Group {
            if let text {
                DefinitionBox(text: text, tint: item.change.tint, marks: marks)
            } else {
                Text("Missing").font(.callout.italic()).foregroundStyle(.secondary).padding(8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

private struct DefinitionBox: View {
    let text: String
    let tint: Color
    /// The words that differ from the other side.
    var marks: [Range<String.Index>] = []

    private var marked: AttributedString {
        var marked = AttributedString(text)
        for mark in marks {
            guard let range = Range(mark, in: marked) else { continue }
            marked[range].backgroundColor = tint.opacity(0.45)
            // Not by colour alone.
            marked[range].inlinePresentationIntent = .stronglyEmphasized
        }
        return marked
    }

    var body: some View {
        Text(marked)
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
    }
}

// MARK: - Words and colours

private extension SchemaComparison.Change {
    var tint: Color {
        switch self {
        case .different: .orange
        case .onlyInSource: .green
        case .onlyInTarget: .red
        }
    }
}

private extension SchemaComparison.Object {
    var title: String { name.schema.map { "\($0).\(name.name)" } ?? name.name }
}

private extension SchemaComparison.ObjectKind {
    var icon: String {
        switch self {
        case .table, .foreignTable: "tablecells"
        case .view, .materializedView: "eye"
        case .enumType: "list.bullet"
        case .sequence: "number"
        }
    }
}

private extension SchemaComparison.ItemKind {
    var title: LocalizedStringKey {
        switch self {
        case .column: "Column"
        case .primaryKey: "Primary Key"
        case .foreignKey: "Foreign Key"
        case .unique: "Unique Constraint"
        case .check: "Check"
        case .exclusion: "Exclusion Constraint"
        case .index: "Index"
        case .partitioning: "Partitioning"
        case .storageEngine: "Storage Engine"
        case .collation: "Collation"
        case .settings: "Options"
        case .definition: "Definition"
        case .kind: "Kind of Object"
        }
    }
}

private extension SchemaComparison.Facet {
    var title: LocalizedStringKey {
        switch self {
        case .type: "type"
        case .nullability: "NULL allowed"
        case .defaultValue: "default"
        case .supply: "generated value"
        case .collation: "collation"
        case .onUpdate: "on update"
        case .check: "check"
        }
    }
}
