import SwiftUI
import AppKit
import DBKit

/// The value inspector below the results grid: shows the selected cell's full
/// value, pretty-printing JSON when it parses.
struct ValueInspectorPanel: View {
    var tab: QueryTab

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let cell = tab.inspected {
                HStack(spacing: 6) {
                    Text(cell.column).font(.caption.bold())
                    if !cell.typeName.isEmpty {
                        Text(cell.typeName).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let value = cell.value {
                        Text("\(value.count) chars").font(.caption2).foregroundStyle(.tertiary)
                        Button { copyToPasteboard(value) } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copy value")
                    }
                }
                Divider()
                ScrollView {
                    Group {
                        if let value = cell.value {
                            JSONInspectorView(value: value, fallback: inspectorText(value))
                        } else {
                            Text("NULL").font(.callout.monospaced().italic()).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("Select a single cell to inspect its value.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(10)
        .frame(height: 150)
        .background(.ultraThinMaterial)
    }

    /// Pretty-prints a value that is valid JSON; otherwise returns it unchanged. Only
    /// whitespace ever changes, so what is shown is what is stored. The tree gives up
    /// at `JSONText.sizeLimit`, which is where an unformatted single line is least
    /// readable, hence the higher limit here.
    private func inspectorText(_ raw: String) -> String {
        JSONText.prettyPrinted(raw, limit: JSONText.outputLimit) ?? raw
    }

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}
