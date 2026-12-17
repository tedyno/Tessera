import DBKit
import SwiftUI

/// What differs, by which side has it. With a script in the making each object also has a
/// checkbox and says what becomes of it.
struct ComparisonList: View {
    let tab: QueryTab
    @Bindable var model: SchemaComparisonModel
    let comparison: SchemaComparison
    let compare: () -> Void
    @State private var showsIdentical = false

    var body: some View {
        let objects = model.visibleObjects
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter", text: $model.filter).textFieldStyle(.plain)
                }
                .font(.callout)
                Button(action: compare) {
                    Label("Compare Again", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.glassPill)
                .disabled(tab.isRunning)
                .help("Compare Again")
                Menu {
                    Toggle("Ignore index and constraint names", isOn: $model.ignoresNames)
                } label: {
                    Label("Comparison Options", systemImage: "ellipsis").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pillChrome()
                .help("Comparison Options")
            }
            .padding(.leading, ComparisonMetrics.inset)
            .padding(.trailing, 10)
            .padding(.top, 10)
            .padding(.bottom, model.changing == nil ? 6 : 0)
            if model.changing != nil {
                HStack {
                    Toggle(sources: objects.map { inclusion(of: $0.id) }, isOn: \.self) { Text("Select All") }
                        .toggleStyle(.checkbox)
                        .disabled(objects.isEmpty)
                    Spacer()
                    Text("\(model.includedCount) of \(comparison.objects.count) selected").font(.caption).foregroundStyle(.secondary)
                }
                // In line with the checkboxes of the rows, which the list insets by this much.
                .padding(.leading, 16)
                .padding(.trailing, 18)
                .padding(.top, 10)
                .padding(.bottom, 4)
            }
            List(selection: $model.selectedID) {
                section(Text("Different on each side"), .different, nil, objects)
                section(Text("Only in \(model.titles?.first ?? "")"), .onlyInSource, model.source?.tint, objects)
                section(Text("Only in \(model.titles?.second ?? "")"), .onlyInTarget, model.target?.tint, objects)
            }
            .scrollContentBackground(.hidden)
            .onKeyPress(.space) {
                guard model.changing != nil, let id = model.selectedID else { return .ignored }
                model.include([id], !model.isIncluded(id))
                return .handled
            }
            Divider()
            Button { showsIdentical = true } label: {
                Text("^[\(comparison.identicalCount) identical object](inflect: true)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.caption)
            .foregroundStyle(.secondary)
            .disabled(comparison.identical.isEmpty)
            .help("Show Identical Objects")
            .popover(isPresented: $showsIdentical) { IdenticalObjects(objects: comparison.identical) }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
        }
    }

    private func inclusion(of id: String) -> Binding<Bool> {
        Binding(get: { model.isIncluded(id) }, set: { model.include([id], $0) })
    }

    @ViewBuilder
    private func section(_ title: Text, _ change: SchemaComparison.Change, _ dot: Color?,
                         _ objects: [SchemaComparison.Object]) -> some View {
        let matching = objects.filter { $0.change == change }
        if !matching.isEmpty {
            Section {
                ForEach(matching) { row($0) }
            } header: {
                HStack(spacing: 6) {
                    if let dot { Circle().fill(dot).frame(width: 7, height: 7) }
                    title.lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(verbatim: "\(matching.count)")
                }
            }
        }
    }

    private func row(_ object: SchemaComparison.Object) -> some View {
        HStack(spacing: 7) {
            if model.changing != nil {
                Toggle(isOn: inclusion(of: object.id)) { Text("Include in Script") }
                    .toggleStyle(.checkbox).labelsHidden()
            }
            Image(systemName: object.kind.icon).foregroundStyle(.secondary).frame(width: 16)
                .accessibilityLabel(Text(object.kind.title))
            Text(verbatim: object.name.title).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if object.change == .different {
                Text(verbatim: "\(object.items.count)").font(.caption).foregroundStyle(.secondary)
                    .accessibilityLabel("^[\(object.items.count) difference](inflect: true)")
            } else if let isExtra = model.isExtra(object) {
                Text(isExtra ? "to drop" : "will be added").font(.caption.weight(.medium)).foregroundStyle(Ink(isExtra ? .red : .green)).fixedSize()
            }
        }
        .tag(object.id)
        .help(Text(verbatim: object.name.title))
    }
}
