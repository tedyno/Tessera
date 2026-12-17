import SwiftUI
import AppKit
import DBKit
import UniformTypeIdentifiers

/// What the user asked to export. Empty lists mean the whole database.
struct ExportTarget {
    let profileID: UUID
    var schemas: [String] = []
    var tables: [String] = []
}

/// An export or import sheet with what it was resolved to; nil where there is nothing to
/// dump with (SQLite, Redis).
struct DumpSheet: Identifiable {
    let id = UUID()
    let context: ExportContext?
}

/// Connection details resolved for the dump, from the live session when available.
struct ExportContext {
    let kind: DatabaseKind
    let connectionName: String
    let host: String
    let port: Int
    /// The server's own name, where `host` is the local end of a tunnel.
    let serverName: String
    let tls: TLSMode
    let isReadOnly: Bool
    let profileID: UUID
    let user: String
    let database: String
    let password: String?
    /// The live server version string (e.g. "16.2"), used to pick a matching binary.
    let serverVersion: String?
    var schemas: [String]
    var tables: [String]
    /// The live schema tree, so the sheet can offer schema/table checklists.
    var tree: DatabaseTree? = nil

    func connection(database: String? = nil) -> DumpConnection {
        DumpConnection(host: host, port: port, serverName: serverName, user: user,
                       database: database ?? self.database, password: password, tls: tls)
    }
}

extension DumpRunner.Failure {
    /// What the user reads; the tool's own words where it had any.
    var message: String {
        switch self {
        case .cannotRead(let path): String(localized: "Cannot read \(path)")
        case .cannotWrite(let path): String(localized: "Cannot write to \(path)")
        case .damagedFile: String(localized: "The file is damaged or incomplete. Nothing was imported.")
        case .cannotStart(let reason): reason
        case .tool(let message): message
        case .exitCode(let code): String(localized: "Exit code \(code)")
        case .cannotVerifyServer: String(localized: "Through an SSH tunnel, this tool can't check the server's certificate as the connection's TLS mode asks for. A less strict TLS mode in the connection's settings makes it possible.")
        }
    }
}

/// Sheet that configures and runs pg_dump / mysqldump.
struct ExportView: View {
    let context: ExportContext
    let runner: DumpRunner
    /// Where the running dump reports itself, and where it can be stopped.
    let jobs: BackgroundJobsModel
    var onClose: () -> Void

    @State private var database = ""
    @State private var schemasText = ""
    @State private var tablesText = ""
    @State private var includeStructure = true
    @State private var includeData = true
    @State private var dropBeforeCreate = false
    @State private var dropIfExists = false
    @State private var createDatabase = false
    @State private var useInsertStatements = false
    @State private var includeRoutines = true
    @State private var format: DumpOptions.Format = .plain
    @State private var gzip = false

    @State private var showingSchemaPicker = false
    @State private var showingTablePicker = false

    @State private var binaryPath = ""
    @State private var detectedVersion: String?
    @State private var outputURL: URL?
    @State private var running = false
    @State private var resultSuccess: Bool?
    @State private var resultMessage = ""
    /// What a successful dump had to leave out.
    @State private var resultNote: String?
    /// The file the last successful dump wrote — offered to reveal or copy.
    @State private var savedURL: URL?
    /// Size of the output file while the dump runs — see `watchOutputSize`.
    @State private var writtenBytes: Int64 = 0

    private var binaryName: String { DumpTool.binaryName(for: context.kind) }
    private var defaultsKey: String { "tessera.dumpPath.\(context.kind.rawValue)" }
    private var isPostgres: Bool { context.kind == .postgres }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Export \(context.connectionName)").font(.headline)

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("Database").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    TextField("", text: $database).textFieldStyle(.roundedBorder)
                }
                if isPostgres {
                    GridRow {
                        Text("Schemas").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                        HStack {
                            TextField("all schemas (comma-separated)", text: $schemasText)
                                .textFieldStyle(.roundedBorder)
                            multiSelectButton(options: availableSchemas, text: $schemasText,
                                              isPresented: $showingSchemaPicker)
                        }
                    }
                }
                GridRow {
                    Text("Tables").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    HStack {
                        TextField("all tables (comma-separated)", text: $tablesText)
                            .textFieldStyle(.roundedBorder)
                        multiSelectButton(options: availableTables, text: $tablesText,
                                          isPresented: $showingTablePicker)
                    }
                }
                GridRow {
                    Text("Include").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        Toggle("Structure", isOn: $includeStructure)
                        Toggle("Data", isOn: $includeData)
                    }
                }
                GridRow {
                    Text("Options").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Add DROP before CREATE", isOn: $dropBeforeCreate)
                        if isPostgres {
                            Toggle("Use DROP … IF EXISTS", isOn: $dropIfExists)
                                .disabled(!dropBeforeCreate)
                                .padding(.leading, 16)
                        }
                        Toggle("Add CREATE DATABASE", isOn: $createDatabase)
                        Toggle("Use INSERT statements (portable)", isOn: $useInsertStatements)
                        if !isPostgres {
                            Toggle("Include stored routines and events", isOn: $includeRoutines)
                                .disabled(!includeStructure || !splitList(tablesText).isEmpty)
                        }
                    }
                }
                GridRow {
                    Text("Format").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    HStack(spacing: 16) {
                        if isPostgres {
                            Picker("", selection: $format) {
                                Text("Plain SQL").tag(DumpOptions.Format.plain)
                                Text("Custom (pg_restore)").tag(DumpOptions.Format.custom)
                            }
                            .labelsHidden()
                            .fixedSize()
                            .onChange(of: format) { _, _ in
                                if format == .custom { gzip = false }
                                applyExtension()
                            }
                        }
                        Toggle("Compress (gzip)", isOn: $gzip)
                            .disabled(format == .custom)
                            .onChange(of: gzip) { _, _ in applyExtension() }
                    }
                }
                GridRow {
                    Text(binaryName).gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            TextField("Path to \(binaryName)", text: $binaryPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.caption, design: .monospaced))
                                .onChange(of: binaryPath) { _, _ in refreshVersion() }
                                .onSubmit { persistOverride() }
                            Button("Browse…") { browseBinary() }
                            Button("Detect") { setup() }
                        }
                        binaryStatus
                    }
                }
                GridRow {
                    Text("Output").gridColumnAlignment(.trailing).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(outputURL?.lastPathComponent ?? "— choose a file —")
                                .foregroundStyle(outputURL == nil ? .secondary : .primary)
                                .lineLimit(1).truncationMode(.middle)
                            if let folder = outputURL?.deletingLastPathComponent().path {
                                Text(folder).font(.caption2).foregroundStyle(.tertiary)
                                    .lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 8)
                        Button("Choose…") { chooseOutput() }
                    }
                }
            }

            if let success = resultSuccess {
                Label(resultMessage.isEmpty ? (success ? "Done" : "Failed") : resultMessage,
                      systemImage: success ? "checkmark.circle" : "exclamationmark.triangle")
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(success ? .green : .red)
                    .font(.callout)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let resultNote {
                    Label(resultNote, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if success, let savedURL {
                    HStack {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                        }
                        Button("Copy Path") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(savedURL.path, forType: .string)
                        }
                    }
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text("Exporting…").foregroundStyle(.secondary)
                    if writtenBytes > 0 {
                        // ByteCountFormatter localizes the unit itself; monospaced
                        // digits in a fixed slot keep the growing number from
                        // twitching on every update.
                        Text(verbatim: ByteCountFormatter.string(fromByteCount: writtenBytes,
                                                                 countStyle: .file))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .animation(.snappy(duration: 0.25), value: writtenBytes)
                            .frame(minWidth: 80, alignment: .leading)
                    }
                }
                Spacer()
                Button("Close") { onClose() }
                    .keyboardShortcut(.cancelAction)
                Button("Export") { runExport() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canRun)
            }
        }
        .padding(20)
        .frame(width: 560)
        .onAppear(perform: initialSetup)
    }

    // MARK: Schema / table selection

    private var availableSchemas: [String] { context.tree?.schemas.map(\.name) ?? [] }

    /// Every table, schema-qualified on Postgres (`schema.table`) so pg_dump's `-t`
    /// targets the right one; plain names on MySQL (a single database).
    private var availableTables: [String] {
        guard let tree = context.tree else { return [] }
        return tree.schemas.flatMap { namespace in
            namespace.tables.map { isPostgres ? "\(namespace.name).\($0.name)" : $0.name }
        }
    }

    private func selectedSet(_ text: String) -> Set<String> {
        Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    private func multiSelectButton(options: [String], text: Binding<String>,
                                   isPresented: Binding<Bool>) -> some View {
        Button("Choose…") { isPresented.wrappedValue = true }
            .disabled(options.isEmpty)
            .popover(isPresented: isPresented, arrowEdge: .trailing) {
                checklist(options: options, text: text)
            }
    }

    private func checklist(options: [String], text: Binding<String>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(options, id: \.self) { option in
                    Toggle(isOn: Binding(
                        get: { selectedSet(text.wrappedValue).contains(option) },
                        set: { on in
                            var set = selectedSet(text.wrappedValue)
                            if on { set.insert(option) } else { set.remove(option) }
                            text.wrappedValue = set.sorted().joined(separator: ", ")
                        })) {
                        Text(option)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .padding(12)
        }
        .frame(minWidth: 240, maxHeight: 340)
    }

    // MARK: Pieces

    @ViewBuilder private var binaryStatus: some View {
        if binaryPath.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(binaryName) not found. Install it, then set the path:")
                    .font(.caption).foregroundStyle(.orange)
                Text(DumpTool.installHint(for: context.kind))
                    .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                if let detectedVersion {
                    Text(detectedVersion).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
                if versionMismatch {
                    Label("This client is older than the server (\(context.serverVersion ?? "?")) — "
                          + "the dump may be refused. Install a matching \(binaryName).",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption2).foregroundStyle(.orange)
                }
            }
        }
    }

    private var canRun: Bool {
        !binaryPath.isEmpty && outputURL != nil && (includeStructure || includeData)
            && !database.isEmpty && !running
    }

    private var versionMismatch: Bool {
        guard let serverMajor = context.serverVersion.flatMap(DumpTool.majorVersion),
              let clientMajor = detectedVersion.flatMap(DumpTool.majorVersion) else { return false }
        return clientMajor < serverMajor
    }

    // MARK: Setup

    private func initialSetup() {
        if database.isEmpty { database = context.database }
        if schemasText.isEmpty { schemasText = context.schemas.joined(separator: ", ") }
        if tablesText.isEmpty { tablesText = context.tables.joined(separator: ", ") }
        if outputURL == nil { outputURL = defaultOutputURL }
        setup()
    }

    /// Searches fresh for the binary, preferring a still-valid manual override and
    /// otherwise the installed version that best matches this server.
    private func setup() {
        let override = UserDefaults.standard.string(forKey: defaultsKey)
        let serverMajor = context.serverVersion.flatMap(DumpTool.majorVersion)
        Task { @MainActor in
            binaryPath = await runner.locateBest(
                kind: context.kind, serverMajor: serverMajor, override: override) ?? ""
            refreshVersion()
        }
    }

    private func refreshVersion() {
        guard !binaryPath.isEmpty else { detectedVersion = nil; return }
        let path = binaryPath
        Task { detectedVersion = await runner.version(binaryPath: path) }
    }

    private func persistOverride() {
        UserDefaults.standard.set(binaryPath, forKey: defaultsKey)
        refreshVersion()
    }

    private func browseBinary() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        if panel.runModal() == .OK, let url = panel.url {
            binaryPath = url.path
            persistOverride()
        }
    }

    // MARK: Output

    private func chooseOutput() {
        let panel = NSSavePanel()
        panel.directoryURL = outputURL?.deletingLastPathComponent() ?? ExportSettings.directory
        panel.nameFieldStringValue = outputURL?.lastPathComponent ?? defaultFileName
        if panel.runModal() == .OK { outputURL = panel.url }
    }

    private var defaultOutputURL: URL {
        ExportSettings.directory.appendingPathComponent(defaultFileName)
    }

    private var defaultFileName: String {
        let base: String
        if let table = splitList(tablesText).first { base = table }
        else if let schema = splitList(schemasText).first { base = schema }
        else { base = database.isEmpty ? context.database : database }
        return ExportSettings.fileName(base: base, extension: fileExtension)
    }

    private var fileExtension: String {
        if format == .custom { return "dump" }
        return gzip ? "sql.gz" : "sql"
    }

    /// Keeps the output file's extension in step with the format/gzip choice.
    private func applyExtension() {
        guard let outputURL else { return }
        var name = outputURL.lastPathComponent
        for suffix in [".sql.gz", ".sql", ".dump"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count))
            break
        }
        self.outputURL = outputURL.deletingLastPathComponent()
            .appendingPathComponent("\(name).\(fileExtension)")
    }

    // MARK: Run

    private func splitList(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func runExport() {
        guard let outputURL else { return }
        running = true
        resultSuccess = nil
        resultNote = nil
        savedURL = nil
        let options = DumpOptions(
            schemas: isPostgres ? splitList(schemasText) : [],
            tables: splitList(tablesText),
            includeStructure: includeStructure, includeData: includeData,
            dropBeforeCreate: dropBeforeCreate,
            dropIfExists: isPostgres && dropIfExists,
            createDatabase: createDatabase,
            useInsertStatements: useInsertStatements,
            format: isPostgres ? format : .plain,
            gzip: gzip,
            includeRoutines: includeRoutines)
        let connection = context.connection(database: database)
        writtenBytes = 0
        // The dump keeps running if the sheet is closed, so it belongs in the
        // background-task list — that's also where it can be stopped from.
        let cancellation = DumpRunner.Cancellation()
        let job = jobs.start(title: String(localized: "Dumping \(outputURL.lastPathComponent)"),
                             fileURL: outputURL,
                             onCancel: { cancellation.cancel() })
        Task {
            let watcher = Task { await watchOutputSize(DumpRunner.partialURL(for: outputURL), job: job) }
            let (outcome, missing) = await runner.dumpWithRoutinesIfAllowed(
                engine: context.kind, binaryPath: binaryPath, connection: connection,
                options: options, to: outputURL, cancellation: cancellation)
            watcher.cancel()
            running = false
            switch outcome {
            case .succeeded:
                resultSuccess = true
                resultNote = missing.map { String(localized: "Stored routines and events are missing: \($0.message)") }
                resultMessage = String(localized: "Saved to \(outputURL.path)")
                savedURL = outputURL
                jobs.finish(job, state: .succeeded, detail: resultNote)
            case .cancelled:
                jobs.finish(job, state: .cancelled)
            case .failed(let failure):
                resultSuccess = false
                resultMessage = failure.message
                jobs.finish(job, state: .failed(failure.message))
            }
            if outcome == .succeeded, ExportSettings.revealAfterExport {
                NSWorkspace.shared.activateFileViewerSelecting([outputURL])
            }
        }
    }

    /// Reports how far the dump has got by watching the output file grow. pg_dump and
    /// mysqldump say nothing about their progress, but the file is honest — and it is
    /// the difference between "still working" and an apparent freeze on a big database.
    /// Runs until cancelled, which the caller does as soon as the dump returns.
    private func watchOutputSize(_ url: URL, job: UUID) async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            writtenBytes = (attributes?[.size] as? NSNumber)?.int64Value ?? writtenBytes
            guard writtenBytes > 0 else { continue }
            jobs.update(job, detail: ByteCountFormatter.string(fromByteCount: writtenBytes,
                                                               countStyle: .file))
        }
    }
}
