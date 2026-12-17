import DBKit
import SwiftUI

/// The two sides, each one a button that picks another connection.
struct ComparisonHeader: View {
    let tab: QueryTab
    let model: SchemaComparisonModel
    let actions: ComparisonActions
    @Binding var choosing: ComparisonSide?
    let isNarrow: Bool

    @State private var hovered: ComparisonSide?

    /// Another database means another comparison; that is for after the script.
    private var canChoose: Bool { model.changing == nil && !isBusy }
    private var isBusy: Bool { model.phase == .reading || tab.isRunning }

    var body: some View {
        let titles = model.titles
        HStack(spacing: 10) {
            side(.source, model.source, title: titles?.first ?? model.source?.fullName, state: model.sourceState)
            turn
            side(.target, model.target, title: titles?.second ?? model.target?.fullName, state: model.targetState)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    private var turn: some View {
        let title: LocalizedStringKey = model.changing == nil ? "Swap Sides" : "Change the Other Side Instead"
        return Button { actions.turn(tab) } label: {
            Label(title, systemImage: model.changing == nil ? "arrow.left.arrow.right" : model.changing == .source ? "arrow.left" : "arrow.right")
                .labelStyle(.iconOnly)
                .frame(width: 14)
        }
        .buttonStyle(.glassPill)
        .disabled(isBusy || model.targetID == nil)
        .help(title)
    }

    private func side(_ side: ComparisonSide, _ connection: ComparedConnection?, title: String?,
                      state: SchemaComparisonModel.SideState) -> some View {
        let isChosen = Binding(get: { choosing == side }, set: { choosing = $0 ? side : nil })
        return Button { choosing = side } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    if let color = connection?.tint { Circle().fill(color).frame(width: 9, height: 9) }
                    if let title {
                        Text(verbatim: title).fontWeight(.semibold).truncationMode(.middle)
                    } else {
                        Text("Choose a database…").foregroundStyle(.secondary)
                    }
                    if connection?.isReadOnly == true {
                        Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.secondary)
                            .help("read-only").accessibilityLabel("read-only")
                    }
                    Spacer(minLength: 4)
                    if model.changing != nil {
                        Text(model.mark(side) != nil ? "will change" : "model")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(model.mark(side).map { AnyShapeStyle(Ink($0)) } ?? AnyShapeStyle(.secondary))
                            .fixedSize()
                    }
                }
                .font(.system(size: 16))
                if let connection {
                    detail(connection, state).font(.callout).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .comparisonSurface(model.mark(side), cornerRadius: 10)
            .background(.quaternary.opacity(hovered == side && canChoose ? 0.4 : 0), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .allowsHitTesting(canChoose)
        .onHover { hovered = $0 ? side : hovered == side ? nil : hovered }
        .help(canChoose ? Text("Choose Another Database…") : Text(verbatim: title ?? ""))
        .popover(isPresented: isChosen, arrowEdge: .bottom) {
            ConnectionPickerPopover(
                options: actions.options(side == .source ? model.targetID : model.sourceID),
                currentID: connection?.id, isPresented: isChosen,
                onSelect: { actions.choose($0, side == .source, tab) })
        }
    }

    /// Where it is, or how far reading it has got.
    @ViewBuilder
    private func detail(_ connection: ComparedConnection, _ state: SchemaComparisonModel.SideState) -> some View {
        switch state {
        case .connecting: Text("Connecting…")
        case .reading: Text("Reading the schema…")
        case .failed: Text("Could not be read").foregroundStyle(Ink(.red))
        case .loaded(let count) where model.phase == .reading || model.phase == .failed:
            Text("Read, ^[\(count) object](inflect: true)")
        case .waiting, .loaded:
            let place = connection.host.isEmpty || isNarrow ? connection.database : "\(connection.database) @ \(connection.host)"
            Text(verbatim: [place, connection.server].compactMap(\.self).joined(separator: " · ")).truncationMode(.middle)
        }
    }
}

/// "● Production / shop ⇄ ● Staging / shop", for a tab. An arrow in place of the pair of
/// them says which one is to change.
struct ComparisonDirectionLabel: View {
    let source: ComparedConnection
    let target: ComparedConnection?
    let titles: ComparedSides.Titles?
    var changing: ComparisonSide?

    var body: some View {
        HStack(spacing: 4) {
            side(source, titles?.first ?? source.fullName)
            Image(systemName: changing == nil ? "arrow.left.arrow.right" : changing == .source ? "arrow.left" : "arrow.right")
                .font(.system(size: 8, weight: .semibold))
            if let target, let titles { side(target, titles.second) } else { Text(verbatim: "?") }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .help(Text(verbatim: [titles?.first, titles?.second].compactMap(\.self).joined(separator: " – ")))
    }

    private func side(_ connection: ComparedConnection, _ name: String) -> some View {
        HStack(spacing: 4) {
            if let color = connection.tint { Circle().fill(color).frame(width: 6, height: 6) }
            Text(verbatim: ConnectionPlace.shortened([name], limit: 28)).lineLimit(1)
        }
    }
}
