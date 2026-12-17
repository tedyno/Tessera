import DBKit
import SwiftUI

/// What a comparison tab asks of the app; the tab itself knows no connections.
struct ComparisonActions {
    /// Connections that can be compared with the given one.
    var options: (UUID?) -> [ConnectionOption]
    var choose: (_ profileID: UUID, _ isSource: Bool, QueryTab) -> Void
    /// Swaps the sides or, with a script in the making, turns the way it goes.
    var turn: (QueryTab) -> Void
    var compare: (QueryTab) -> Void
    var openScript: (QueryTab) -> Void
    var saveScript: (QueryTab) -> Void
    var edit: (_ profileID: UUID) -> Void
}

/// Two connections' schemas beside each other and what differs between them. That is all
/// there is to it unless a script is asked for, which first takes saying which side should
/// change. Nothing here runs SQL that changes anything; the script ends up in a console for
/// the user to run.
struct SchemaComparisonView: View {
    let tab: QueryTab
    @Bindable var model: SchemaComparisonModel
    let actions: ComparisonActions
    /// Whether keyboard shortcuts are meant for this pane.
    var isFocused = true

    /// The side whose connection is being chosen.
    @State private var choosing: ComparisonSide?
    @State private var isNarrow = false

    var body: some View {
        VStack(spacing: 0) {
            ComparisonHeader(tab: tab, model: model, actions: actions, choosing: $choosing,
                             isNarrow: isNarrow)
            notices
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if !isIdentical {
                Divider()
                ComparisonActionBar(tab: tab, model: model, actions: actions, isFocused: isFocused)
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 820 } action: { isNarrow = $0 }
        // Looking at another object is done with the script out of the way.
        .onChange(of: model.selectedID) { if model.selectedID != nil { model.isPreviewing = false } }
    }

    private var isIdentical: Bool { model.phase == .done && model.comparison?.objects.isEmpty == true }

    @ViewBuilder
    private var notices: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let titles = model.titles, titles.isNameShared, let target = model.target {
                HStack(spacing: 6) {
                    Text("Both connections have the same name, so they go by their server here.")
                    Button("Rename…") { actions.edit(target.id) }.buttonStyle(.link)
                }
            }
            if let comparison = model.comparison, comparison.wordingMayDiffer, !comparison.objects.isEmpty {
                Text("The servers run different versions (\(comparison.source.serverVersion) and \(comparison.target.serverVersion)), so some definitions may differ in wording only.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ComparisonMetrics.inset)
        .padding(.bottom, hasNotice ? 8 : 0)
    }

    private var hasNotice: Bool {
        model.titles?.isNameShared == true
            || model.comparison.map { $0.wordingMayDiffer && !$0.objects.isEmpty } == true
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle: introduction
        case .reading: ProgressView()
        case .failed: failure
        case .done:
            if let comparison = model.comparison {
                if comparison.objects.isEmpty {
                    ComparisonIdentical(comparison: comparison, compare: { actions.compare(tab) })
                } else {
                    differences(comparison)
                }
            }
        }
    }

    private var listWidth: CGFloat { isNarrow ? 250 : 300 }

    private func differences(_ comparison: SchemaComparison) -> some View {
        HStack(spacing: 0) {
            ComparisonList(tab: tab, model: model, comparison: comparison, compare: { actions.compare(tab) })
                .frame(width: listWidth)
            Divider()
            Group {
                if model.isPreviewing {
                    ComparisonScriptView(tab: tab, model: model, actions: actions)
                } else if let object = model.selected, let titles = model.titles {
                    ComparisonDetail(model: model, object: object, titles: titles, isNarrow: isNarrow)
                        .id(object.id)
                } else {
                    Text("Select an object to see how it differs").foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var introduction: some View {
        ContentUnavailableView {
            Label("Compare two schemas", systemImage: QueryTab.Kind.comparison.icon)
        } description: {
            VStack(spacing: 4) {
                Text(Self.scope)
            }
        }
    }

    static let scope: LocalizedStringKey =
        "Functions, triggers, privileges, comments, partitions and the order of columns are left out."

    private var failure: some View {
        let titles = model.titles
        return VStack(spacing: 0) {
            if let message = model.sourceState.failure, let id = model.sourceID {
                failure(of: titles?.first ?? "", message, id: id, side: .source)
            }
            if let message = model.targetState.failure, let id = model.targetID {
                failure(of: titles?.second ?? "", message, id: id, side: .target)
            }
        }
    }

    private func failure(of name: String, _ message: String, id: UUID, side: ComparisonSide) -> some View {
        ContentUnavailableView {
            Label("The schema of \(name) could not be read", systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: message).textSelection(.enabled)
        } actions: {
            HStack {
                Button("Try Again") { actions.compare(tab) }
                Button("Edit Connection…") { actions.edit(id) }
                Button("Choose Another Database…") { choosing = side }
            }
            .buttonStyle(.glassPill)
            .fixedSize()
        }
    }
}

// MARK: - Identical

private struct ComparisonIdentical: View {
    let comparison: SchemaComparison
    let compare: () -> Void
    @State private var showsObjects = false

    var body: some View {
        ContentUnavailableView {
            Label { Text("The schemas match") } icon: {
                Image(systemName: "checkmark.circle").foregroundStyle(Ink(.green))
            }
        } description: {
            VStack(spacing: 4) {
                Text("^[\(comparison.identicalCount) object](inflect: true) compared.")
                Text(SchemaComparisonView.scope).font(.caption)
            }
        } actions: {
            HStack {
                Button("Compare Again", action: compare)
                Button("Show Identical Objects") { showsObjects = true }
                    .disabled(comparison.identical.isEmpty)
                    .popover(isPresented: $showsObjects) { IdenticalObjects(objects: comparison.identical) }
            }
            .buttonStyle(.glassPill)
            .fixedSize()
        }
    }
}

struct IdenticalObjects: View {
    let objects: [SchemaComparison.Identical]

    var body: some View {
        List(objects) { object in
            Label { Text(verbatim: object.name.title) } icon: { Image(systemName: object.kind.icon) }
                .help(Text(verbatim: object.name.title))
        }
        .scrollContentBackground(.hidden)
        .frame(width: 300, height: min(CGFloat(objects.count) * 28 + 24, 360))
    }
}

// MARK: - Shared pieces

enum ComparisonMetrics {
    /// What everything below the tab bar is set in by.
    static let inset: CGFloat = 16
}

extension View {
    /// The quiet surface a side of the comparison sits on, tinted if it is the one to change.
    func comparisonSurface(_ tint: Color?, cornerRadius: CGFloat) -> some View {
        background(tint.map { AnyShapeStyle($0.opacity(0.13)) } ?? AnyShapeStyle(.quaternary.opacity(0.4)),
                   in: RoundedRectangle(cornerRadius: cornerRadius))
    }
}

extension SchemaComparisonModel {
    /// What marks this side when it is the one to change: its own colour, or the app's.
    func mark(_ side: ComparisonSide) -> Color? {
        changing == side ? changed?.tint ?? .accentColor : nil
    }
}

/// A colour as text: bright on dark, deepened on light, where it could not be read.
struct Ink: ShapeStyle {
    let color: Color
    init(_ color: Color) { self.color = color }

    func resolve(in environment: EnvironmentValues) -> Color {
        environment.colorScheme == .dark ? color.mix(with: .white, by: 0.2) : color.mix(with: .black, by: 0.42)
    }
}

extension ComparedConnection {
    var tint: Color? { ConnectionPalette.color(color) }
}

extension SchemaDescription.ObjectName {
    var title: String { schema.map { "\($0).\(name)" } ?? name }
}

extension SchemaComparison.ObjectKind {
    var icon: String {
        switch self {
        case .table, .foreignTable: "tablecells"
        case .view, .materializedView: "eye"
        case .enumType: "list.bullet"
        case .sequence: "number"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .table: "Table"
        case .foreignTable: "Foreign Table"
        case .view: "View"
        case .materializedView: "Materialized View"
        case .enumType: "Enum"
        case .sequence: "Sequence"
        }
    }
}
