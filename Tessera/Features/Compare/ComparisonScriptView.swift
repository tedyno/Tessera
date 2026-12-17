import AppKit
import DBKit
import SwiftUI

/// The script as it stands for the chosen objects, to be read before it goes anywhere.
struct ComparisonScriptView: View {
    let tab: QueryTab
    let model: SchemaComparisonModel
    let actions: ComparisonActions

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        details(withTransaction: true)
                        details(withTransaction: false)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    CopyScriptButton(model: model).buttonStyle(.glassPill).fixedSize()
                    Button("Save As…") { actions.saveScript(tab) }
                        .buttonStyle(.glassPill)
                        .fixedSize()
                        .disabled(model.script == nil || model.isWriting)
                }
                if let lossy = model.script?.removals.count(where: \.losesData), lossy > 0 {
                    Label("^[\(lossy) statement](inflect: true) that would lose data, commented out in the script",
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink(.red))
                }
                if model.changed?.isReadOnly == true {
                    Label("You marked this connection read-only. Tessera asks before anything writes to it.", systemImage: "lock")
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(.horizontal, ComparisonMetrics.inset)
            .padding(.vertical, 10)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func details(withTransaction: Bool) -> some View {
        HStack(spacing: 4) {
            Text("^[\(model.includedCount) object](inflect: true)")
            if let script = model.script, let count = model.statementCount {
                Text(verbatim: "·")
                Text("^[\(count) statement](inflect: true)")
                if withTransaction, script.isTransactional {
                    Text(verbatim: "·")
                    if script.leadingCount > 0 {
                        Text("^[\(script.leadingCount) statement](inflect: true) ahead of the transaction")
                    } else {
                        Text("in a transaction")
                    }
                }
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private var content: some View {
        if let error = model.scriptError {
            ContentUnavailableView {
                Label("The script could not be put together", systemImage: "exclamationmark.triangle")
            } description: {
                Text(verbatim: error).textSelection(.enabled)
            }
        } else if model.includedCount == 0 {
            Text("Nothing is selected, so there is nothing to write.").foregroundStyle(.secondary)
        } else if let script = model.script, model.statementCount != nil {
            ScriptText(sql: script.text, syntax: tab.session?.dialect.syntax ?? .postgres)
                .opacity(model.isWriting ? 0.5 : 1)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

struct CopyScriptButton: View {
    let model: SchemaComparisonModel
    @State private var hasCopied = false

    var body: some View {
        Button {
            guard let script = model.script else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(script.text, forType: .string)
            hasCopied = true
        } label: {
            Label(hasCopied ? "Copied" : "Copy", systemImage: hasCopied ? "checkmark" : "doc.on.doc")
        }
        .disabled(model.script == nil || model.statementCount == nil || model.isWriting || model.includedCount == 0)
        .onChange(of: model.script?.text) { hasCopied = false }
    }
}

/// SQL to read: coloured, with line numbers. Line by line, as a script for a whole
/// database runs to thousands of them.
private struct ScriptText: View {
    let sql: String
    let syntax: SQLSyntax
    @State private var lines: [AttributedString] = []

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(lines.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(verbatim: "\(index + 1)")
                            .foregroundStyle(.tertiary)
                            .frame(width: 34, alignment: .trailing)
                            .accessibilityHidden(true)
                        Text(lines[index]).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.vertical, 12)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: sql) { lines = Self.lines(of: SQLColors.coloured(sql, syntax: syntax)) }
    }

    private static func lines(of text: AttributedString) -> [AttributedString] {
        text.characters.split(separator: "\n", omittingEmptySubsequences: false).map {
            AttributedString(text[$0.startIndex..<$0.endIndex])
        }
    }
}

// MARK: - Action bar

/// What the comparison came to, with a way to a script; then which side that changes and
/// where it can go.
struct ComparisonActionBar: View {
    let tab: QueryTab
    @Bindable var model: SchemaComparisonModel
    let actions: ComparisonActions
    let isFocused: Bool

    private var needsAcknowledging: Bool { model.changed?.isReadOnly == true && model.isPreviewing }

    var body: some View {
        HStack(spacing: 10) {
            summary
                .foregroundStyle(model.changing == nil ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            buttons.fixedSize().layoutPriority(1)
        }
        .font(.callout)
        .padding(.horizontal, ComparisonMetrics.inset)
        .frame(height: TabChrome.toolbarHeight)
    }

    private var summary: Text {
        switch model.phase {
        case .idle, .reading, .failed: Text("Both databases are only read.")
        case .done:
            if let changed = model.direction?.changed { Text("\(changed) will change") }
            else { Text("^[\(model.comparison?.objects.count ?? 0) different object](inflect: true)") }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch model.phase {
        case .idle:
            primary("Compare", systemImage: QueryTab.Kind.comparison.icon) { actions.compare(tab) }
                .disabled(!model.isReadyToCompare)
        case .reading: Button("Cancel") { tab.stop() }.buttonStyle(.glassPill)
        case .failed: EmptyView()
        case .done where model.changing == nil: prepare
        case .done: scriptButtons
        }
    }

    /// The one place that asks which side should change. There is no default to be had.
    private var prepare: some View {
        Menu("Prepare Script") {
            Section("Which database should change?") {
                if let titles = model.titles {
                    choice(titles.first, model.source, .source)
                    choice(titles.second, model.target, .target)
                }
            }
        }
        .menuStyle(.borderlessButton).controlSize(.small).fixedSize().pillChrome()
        .help("Puts together SQL that would make one side match the other. It only gets written, not run.")
    }

    private func choice(_ name: String, _ connection: ComparedConnection?, _ side: ComparisonSide) -> some View {
        Button { model.prepareScript(changing: side) } label: {
            if connection?.isReadOnly == true {
                Label { Text(verbatim: name) } icon: { Image(systemName: "lock.fill") }
            } else {
                Text(verbatim: name)
            }
        }
    }

    private func primary(_ title: LocalizedStringKey, systemImage: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: systemImage) }
            .buttonStyle(.glassPillProminent)
            .keyboardShortcut(isFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
    }

    private var scriptButtons: some View {
        HStack(spacing: 8) {
            if needsAcknowledging {
                Toggle("I know it is read-only", isOn: $model.isAcknowledged).toggleStyle(.checkbox)
            }
            Button("Just Compare") { model.leaveScript() }
                .buttonStyle(.glassPill)
                .help("Drops the script and goes back to comparing")
            if model.isPreviewing {
                // No shortcut here: a second ⌘↩ must not carry the script on into a console,
                // where a third would run it.
                Button("Open in Editor") { actions.openScript(tab) }
                    .buttonStyle(.glassPillProminent)
                    .disabled(!isReady || needsAcknowledging && !model.isAcknowledged)
                    .help("Opens it in a new tab connected to \(model.direction?.changed ?? ""). You run it yourself.")
            } else {
                primary("Show Script", systemImage: "scroll") { model.showScript() }
            }
        }
    }

    private var isReady: Bool {
        model.script != nil && model.statementCount != nil && !model.isWriting && model.includedCount > 0
    }
}
