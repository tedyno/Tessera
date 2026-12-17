import DBKit
import SwiftUI

/// How one object differs: both definitions beside each other and, with a script in the
/// making, what it does about every difference.
struct ComparisonDetail: View {
    let model: SchemaComparisonModel
    let object: SchemaComparison.Object
    let titles: ComparedSides.Titles
    let isNarrow: Bool

    var body: some View {
        VStack(spacing: 0) {
            heading
            Divider()
            ScrollView {
                if object.change == .different { items } else { oneSided }
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: object.kind.icon).foregroundStyle(.secondary)
                Text(verbatim: object.name.title)
                    .font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Text(object.kind.title).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 8)
                if model.changing != nil {
                    Toggle(isOn: Binding(get: { model.isIncluded(object.id) }, set: { model.include([object.id], $0) })) {
                        Text("Include in Script")
                    }
                    .toggleStyle(.checkbox)
                    .fixedSize()
                }
            }
            // Says once, and in sight while scrolling, which column is which.
            if !isNarrow {
                ComparisonColumns(isNarrow: false) {
                    SideName(name: titles.first, dot: model.source?.tint)
                    SideName(name: titles.second, dot: model.target?.tint)
                }
            }
        }
        .padding(.horizontal, ComparisonMetrics.inset)
        .padding(.top, 12)
        .padding(.bottom, 7)
    }

    // MARK: On both sides

    private var items: some View {
        let effects = model.effects(on: object)
        // Lazy: a wide table can differ in hundreds of columns.
        return LazyVStack(alignment: .leading, spacing: 16) {
            ForEach(object.items) { item in
                ComparisonItemRow(model: model, item: item, effect: effects[item.id], titles: titles, isNarrow: isNarrow)
            }
        }
        .padding(.horizontal, ComparisonMetrics.inset)
        .padding(.vertical, 12)
    }

    // MARK: On one side only

    private var oneSided: some View {
        let isOnRight = object.change == .onlyInTarget
        let definition = DefinitionText(text: object.outline.joined(separator: "\n"), tint: model.mark(isOnRight ? .target : .source))
        let absence = Text("\(isOnRight ? titles.first : titles.second) doesn't have this").foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 6)
        return VStack(alignment: .leading, spacing: 14) {
            ComparisonColumns(isNarrow: isNarrow) {
                if isOnRight { absence; definition } else { definition; absence }
            }
            if let isExtra = model.isExtra(object) {
                if isExtra {
                    removal
                } else {
                    (model.isCreatedByHand(object) ? Text("The script can't create it; its last part says why.") : Text("The script creates it."))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, ComparisonMetrics.inset)
        .padding(.vertical, 10)
    }

    private var removal: some View {
        let dependents = model.dependents(of: object).map(\.title)
        return VStack(alignment: .leading, spacing: 4) {
            if object.kind == .table {
                Label("Dropping it would take its data along.", systemImage: "exclamationmark.triangle").foregroundStyle(Ink(.red))
            }
            Text("The script has the DROP commented out. Uncomment it only if it should really go.")
            if !dependents.isEmpty {
                Text("These refer to it and would have to go first: \(dependents.joined(separator: ", "))")
            }
        }
        .foregroundStyle(.secondary)
    }
}

/// The two sides in columns of equal width, or one above the other where that is too tight.
private struct ComparisonColumns<Content: View>: View {
    let isNarrow: Bool
    @ViewBuilder let content: Content

    var body: some View {
        let layout = isNarrow ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        layout {
            ForEach(subviews: content) { $0.frame(maxWidth: .infinity, alignment: .topLeading) }
        }
        // Both as tall as the taller one.
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SideName: View {
    let name: String
    let dot: Color?

    var body: some View {
        HStack(spacing: 5) {
            if let dot { Circle().fill(dot).frame(width: 6, height: 6) }
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// One difference: what it is about, what becomes of it if anything, then both definitions.
private struct ComparisonItemRow: View {
    let model: SchemaComparisonModel
    let item: SchemaComparison.Item
    let effect: SchemaSyncScript.Effect?
    let titles: ComparedSides.Titles
    let isNarrow: Bool

    var body: some View {
        let diff = WordingDiff(source: item.source ?? "", target: item.target ?? "")
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if !item.name.isEmpty {
                    Text(verbatim: item.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
                about.foregroundStyle(.secondary).lineLimit(1)
            }
            .font(.callout)
            ComparisonColumns(isNarrow: isNarrow) {
                side(.source, item.source, marks: diff.source)
                side(.target, item.target, marks: diff.target)
            }
            if let effect { outcome(effect).font(.caption) }
        }
        .accessibilityElement(children: .combine)
    }

    /// "Column · type, default"
    private var about: Text {
        var details = item.facets.map { Text($0.title) }
        if item.isRenamed { details.append(Text("only the name differs")) }
        guard let first = details.first else { return Text(item.kind.title) }
        return Text("\(Text(item.kind.title)) · \(details.dropFirst().reduce(first) { Text("\($0), \($1)") })")
    }

    @ViewBuilder
    private func outcome(_ effect: SchemaSyncScript.Effect) -> some View {
        let statement = Text(verbatim: effect.summary).monospaced()
        switch effect.outcome {
        case .runs: statement.foregroundStyle(.secondary)
        case .commentedOut(let losesData):
            Text("\(statement) · \(losesData ? Text("would lose data, commented out") : Text("commented out"))")
                .foregroundStyle(losesData ? AnyShapeStyle(Ink(.red)) : AnyShapeStyle(.secondary))
                .help("The script has the DROP commented out. Uncomment it only if it should really go.")
        case .byHand:
            Text("To be done by hand").foregroundStyle(Ink(.orange))
                .help("The database can't change this in place. The script says what is left to do.")
        }
    }

    private func side(_ side: ComparisonSide, _ text: String?, marks: [Range<String.Index>]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // One above the other, the headings of the columns don't tell them apart.
            if isNarrow {
                SideName(name: side == .source ? titles.first : titles.second,
                         dot: side == .source ? model.source?.tint : model.target?.tint)
            }
            DefinitionText(text: text, tint: model.mark(side), marks: marks)
        }
    }
}

private struct DefinitionText: View {
    /// Nil for what this side lacks.
    let text: String?
    /// The colour of the side that changes; nil for any other.
    let tint: Color?
    /// The words that differ from the other side.
    var marks: [Range<String.Index>] = []

    private func marked(_ text: String) -> AttributedString {
        var marked = AttributedString(text)
        for mark in marks {
            guard let range = Range(mark, in: marked) else { continue }
            marked[range].backgroundColor = .yellow.opacity(0.28)
        }
        return marked
    }

    var body: some View {
        Group {
            if let text {
                Text(marked(text)).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
            } else {
                Text("Missing").font(.callout).foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .comparisonSurface(tint, cornerRadius: 6)
    }
}

// MARK: - Words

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
