import SwiftUI
import Sparkle

@main
struct TesseraApp: App {
    @NSApplicationDelegateAdaptor(QuitGuard.self) private var quitGuard
    @State private var app = AppModel()
    /// The user's light/dark override; `nil` follows the system. Applied app-wide
    /// via `NSApp.appearance` (see `AppTheme.applyToApp`), so every window and its
    /// titlebar stay in sync — including the Settings window.
    @AppStorage(AppTheme.key) private var themeRaw = AppTheme.system.rawValue
    /// Drives the Dock icon, which follows the chosen backdrop + light/dark.
    @AppStorage(BackdropStyle.key) private var backdropRaw = BackdropStyle.monokai.rawValue
    /// Drives Sparkle auto-updates (checks the appcast, downloads, installs).
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)

    private func applyAppearance() {
        AppTheme.applyToApp()
        ThemeIcon.apply()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(app: app)
                .onAppear {
                    quitGuard.confirmsQuitting = { [app] in app.console.confirmsQuitting() }
                    applyAppearance()
                    ThemeIcon.startObservingSystemAppearance()
                }
                .onChange(of: themeRaw) { applyAppearance() }
                .onChange(of: backdropRaw) { ThemeIcon.apply() }
                .onOpenURL { app.openExternal($0) }
                // A file opened from Finder goes to the existing window rather than
                // spawning a second one.
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .symbolColorRenderingMode(.gradient)
        }
        .handlesExternalEvents(matching: ["*"])
        // Frameless chrome: the gradient backdrop and floating cards own the
        // window; the traffic lights float over the top-left card area.
        .windowStyle(.hiddenTitleBar)
        // With no title bar there's little left to grab the window by, so the
        // bare gradient between the cards becomes a drag handle. Interactive
        // content (grid, editor, diagram) keeps its own gestures — only the
        // backdrop itself moves the window.
        .windowBackgroundDragBehavior(.enabled)
        .defaultSize(width: 1240, height: 760)
        .commands {
            TesseraCommands(app: app)
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updaterController.updater.checkForUpdates() }
            }
        }

        Settings {
            SettingsView(connections: app.connections)
                // Both scenes, or the Settings window would be the one place in
                // the app still drawing flat symbols.
                .symbolColorRenderingMode(.gradient)
        }
    }
}

/// Lets the app ask before quitting loses something.
@MainActor
final class QuitGuard: NSObject, NSApplicationDelegate {
    var confirmsQuitting: () -> Bool = { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        confirmsQuitting() ? .terminateNow : .terminateCancel
    }
}

/// Menu-bar commands and their keyboard shortcuts.
struct TesseraCommands: Commands {
    let app: AppModel

    var body: some Commands {
        // The GPL asks a program with a user interface to show its legal notices.
        CommandGroup(replacing: .appInfo) {
            Button("About Tessera") { Self.showAbout() }
        }

        // Replace the default "New Window" (⌘N) — a single-window DB client doesn't
        // need it. ⌘N goes to "Add Row" (Query menu); New Connection moves to ⇧⌘N.
        CommandGroup(replacing: .newItem) {
            Button("New Connection…") { app.newConnection() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
        }

        CommandGroup(after: .importExport) {
            Button("Export Connections…") { app.exportAllConnections() }
            Button("Import Connections…") { app.importConnectionsFile() }
        }

        CommandGroup(replacing: .sidebar) {
            Button("Toggle Sidebar") { app.toggleSidebar() }
                .keyboardShortcut("s", modifiers: .command)
        }

        CommandMenu("Query") {
            Button("Command Palette…") { app.showingCommandPalette = true }
                .keyboardShortcut("k", modifiers: .command)
            Button("Search Everywhere…") { app.showingSpotlight = true }
                .keyboardShortcut("o", modifiers: [.shift, .command])

            Divider()

            Button("Run") { app.runActiveQuery() }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!app.canRun)
            Button("Stop") { app.stopActiveQuery() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!app.isRunning)
            Button("Explain") { app.explainActiveQuery(analyze: false) }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(!app.canExplain)
            Button("Explain Analyze") { app.explainActiveQuery(analyze: true) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!app.canExplainAnalyze)

            Divider()

            Button("New Query Tab") { app.newTab() }
                .keyboardShortcut("t")
            Button("Close Tab") { app.closeActiveTab() }
                .keyboardShortcut("w")

            Button("Export Result as CSV…") { app.exportResult(format: .csv) }
                .disabled(!app.canExportResult)
            Button("Export Result as Excel…") { app.exportResult(format: .xlsx) }
                .disabled(!app.canExportResult)
            Button("Export Result as JSON…") { app.exportResult(format: .json) }
                .disabled(!app.canExportResult)
            Button("Export Result as SQL INSERT…") { app.exportResult(format: .sql) }
                .disabled(!app.canExportResult)

            Divider()

            Button("Open SQL File…") { app.openSQLFile() }
                .keyboardShortcut("o", modifiers: .command)
            Button("Run SQL File…") { app.runSQLFile() }
                .keyboardShortcut("r", modifiers: [.shift, .command])
                .disabled(!app.isConnected)

            Button("Add Row") { app.addRowToActiveTab() }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!app.canEditRows)
            Button("Find…") { app.performFind() }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!app.canFind)

            Divider()

            Button("Focus Editor") { app.focusEditor() }
                .keyboardShortcut("l")
            Button("Format SQL") { app.formatActiveQuery() }
                .keyboardShortcut("f", modifiers: [.shift, .command])
                .disabled(!app.canFormat)
            Button("Refresh") { app.refreshActiveTab() }
                .keyboardShortcut("r")
                .disabled(!app.canRefreshActiveTab)
            Button("Refresh Schema") { app.refreshSchema() }
                .keyboardShortcut("r", modifiers: [.option, .command])
                .disabled(!app.isConnected)
            Button("Compare Schemas…") { app.openComparison() }
            Button("Query History") { app.showHistory() }
                .keyboardShortcut("y")
            Button("MCP Activity") { app.console.openMCPActivity() }

            Divider()

            ForEach(1...9, id: \.self) { index in
                Button("Tab \(index)") { app.selectTab(index - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index)")), modifiers: .command)
            }
        }
    }

    /// The standard About panel, with the copyright and licence terms in the credits.
    private static func showAbout() {
        let notice = String(localized: """
            A native database client for PostgreSQL, MySQL, MariaDB and SQLite.

            Copyright © 2026 David Vaníček

            Tessera is free software under the GNU General Public License, version 3. \
            You may redistribute and modify it under those terms. It comes with \
            absolutely no warranty.

            Includes third-party open-source components (MIT and Apache-2.0 licensed); \
            their notices are in THIRD-PARTY-LICENSES.md alongside the source.
            """)
        let credits = NSAttributedString(
            string: notice,
            attributes: [.font: NSFont.preferredFont(forTextStyle: .callout),
                         .foregroundColor: NSColor.labelColor])
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
}
