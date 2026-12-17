import Foundation

/// Runs the external `pg_dump` / `mysqldump` binaries and their counterparts. Locates
/// them (honouring a user override), reads their version, and streams a dump to a file or
/// back into a database. The unsigned, un-sandboxed build is free to spawn processes.
public struct DumpRunner: Sendable {

    public init() {}

    /// Handle for stopping a dump or restore that is already under way. The service
    /// registers each process it spawns; cancelling terminates them, and cancelling
    /// before they start stops them from starting at all — otherwise a Stop pressed
    /// in the split second before `run()` would be silently ignored.
    public final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [Process] = []
        private var cancelled = false

        public init() {}

        public var isCancelled: Bool { lock.withLock { cancelled } }

        public func cancel() {
            let running: [Process] = lock.withLock {
                cancelled = true
                return processes
            }
            for process in running where process.isRunning { process.terminate() }
        }

        /// False means "already cancelled, don't start this".
        func register(_ process: Process) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                processes.append(process)
                return true
            }
        }

        /// Starts a registered process. A Stop that landed between the two found nothing
        /// running to end, so it is honoured here.
        func start(_ process: Process) throws {
            try process.run()
            if isCancelled { process.terminate() }
        }
    }

    /// Picks the best binary for a server of `serverMajor`: a valid manual override
    /// wins; otherwise, among all installed binaries, the one whose major version
    /// matches the server (or the lowest that is ≥ it, since e.g. pg_dump must be at
    /// least as new as the server). Falls back to the newest, then the first found.
    public func locateBest(kind: DatabaseKind, serverMajor: Int?, override: String?) async -> String? {
        await locateBest(named: DumpTool.binaryName(for: kind), engine: kind,
                         serverMajor: serverMajor, override: override)
    }

    /// Same version-aware search, for any client binary (pg_dump, psql, pg_restore, mysql…).
    public func locateBest(named name: String, engine: DatabaseKind,
                    serverMajor: Int?, override: String?) async -> String? {
        if let override, !override.isEmpty, FileManager.default.isExecutableFile(atPath: override) { return override }
        var candidates = candidateBinaries(named: name, engine: engine)
        if candidates.isEmpty {
            // MariaDB installs mariadb-dump/mariadb, but the plain MySQL clients
            // speak the same protocol — whichever the user has works.
            for fallback in Self.equivalentBinaries[name] ?? [] {
                candidates = candidateBinaries(named: fallback, engine: engine)
                if !candidates.isEmpty { break }
            }
        }
        guard candidates.count > 1, let serverMajor else { return candidates.first }

        var versioned: [(path: String, major: Int)] = []
        for path in candidates {
            if let output = await version(binaryPath: path), let major = DumpTool.majorVersion(output) {
                versioned.append((path, major))
            }
        }
        if let exact = versioned.first(where: { $0.major == serverMajor }) { return exact.path }
        if let atLeast = versioned.filter({ $0.major >= serverMajor }).min(by: { $0.major < $1.major }) {
            return atLeast.path
        }
        if let newest = versioned.max(by: { $0.major < $1.major }) { return newest.path }
        return candidates.first
    }

    /// Interchangeable client binaries, tried in order when the preferred one is
    /// missing (MariaDB ↔ MySQL clients are protocol- and argument-compatible).
    private static let equivalentBinaries: [String: [String]] = [
        "mariadb-dump": ["mysqldump"],
        "mariadb": ["mysql"],
    ]

    /// Every installed copy of the binary: `$PATH`, the known dirs, and versioned
    /// Homebrew formulae (`postgresql@16`, `libpq`, `mysql@8`, …) and Postgres.app.
    private func candidateBinaries(named name: String, engine: DatabaseKind) -> [String] {
        let fileManager = FileManager.default
        var paths: [String] = []
        func add(dir: String) {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fileManager.isExecutableFile(atPath: candidate), !paths.contains(candidate) {
                paths.append(candidate)
            }
        }

        let pathDirectories = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init)
        (pathDirectories + DumpTool.searchDirectories).forEach { add(dir: $0) }

        // Versioned / keg-only Homebrew formulae under opt/.
        let formulaPrefixes: [String] = switch engine {
        case .postgres: ["postgresql", "libpq"]
        case .mysql: ["mysql"]
        case .mariadb: ["mariadb", "mysql"]   // either client dumps MariaDB fine
        case .sqlite: []                      // no external tool
        case .redis: []                       // no SQL dump tool
        }
        for optRoot in ["/opt/homebrew/opt", "/usr/local/opt"] {
            guard let entries = try? fileManager.contentsOfDirectory(atPath: optRoot) else { continue }
            for entry in entries where formulaPrefixes.contains(where: { entry.hasPrefix($0) }) {
                add(dir: (optRoot as NSString).appendingPathComponent(entry + "/bin"))
            }
        }
        // Postgres.app bundles one bin dir per major version.
        if engine == .postgres {
            let versionsRoot = "/Applications/Postgres.app/Contents/Versions"
            if let versions = try? fileManager.contentsOfDirectory(atPath: versionsRoot) {
                for version in versions {
                    add(dir: (versionsRoot as NSString).appendingPathComponent(version + "/bin"))
                }
            }
        }
        return paths
    }

    /// The binary's `--version` string (e.g. "pg_dump (PostgreSQL) 16.2"), or nil.
    public func version(binaryPath: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binaryPath)
                process.arguments = ["--version"]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { return continuation.resume(returning: nil) }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    public enum Outcome: Sendable, Equatable {
        case succeeded
        /// The user stopped it — an outcome to report as such, not a failure.
        case cancelled
        case failed(Failure)
    }

    public enum Failure: Sendable, Equatable {
        case cannotRead(path: String)
        case cannotWrite(path: String)
        /// A compressed dump that doesn't decompress to its end.
        case damagedFile
        /// The tool could not be started.
        case cannotStart(String)
        /// What the tool said before it gave up.
        case tool(String)
        case exitCode(Int32)
        /// See `DumpTool.canVerify`.
        case cannotVerifyServer
    }

    /// Streams a dump to `outputURL`, optionally piped through gzip. The file appears —
    /// and an older one of that name is replaced — only once the dump is complete: half a
    /// dump looks exactly like a whole one. `partialURL` is where it grows meanwhile.
    public func dump(engine: DatabaseKind, binaryPath: String, connection: DumpConnection,
                     options: DumpOptions, to outputURL: URL,
                     cancellation: Cancellation = Cancellation()) async -> Outcome {
        let client = DumpClient(engine: engine, version: await version(binaryPath: binaryPath))
        guard DumpTool.canVerify(client: client, connection: connection) else { return .failed(.cannotVerifyServer) }
        let partial = Self.partialURL(for: outputURL)
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: binaryPath)
        tool.arguments = DumpTool.arguments(client: client, connection: connection, options: options)
        tool.environment = Self.environment(DumpTool.environment(client: client, connection: connection))

        let outcome: Outcome = await Self.offPool {
            guard FileManager.default.createFile(atPath: partial.path, contents: nil),
                  let output = try? FileHandle(forWritingTo: partial) else {
                return .failed(.cannotWrite(path: outputURL.path))
            }
            defer { try? output.close() }
            guard options.gzip else {
                tool.standardOutput = output
                return Self.run([tool], tool: tool, cancellation: cancellation)
            }
            // dump | gzip -c > file.gz
            let gzip = Self.gzip(["-c"])
            let pipe = Pipe()
            tool.standardOutput = pipe
            gzip.standardInput = pipe
            gzip.standardOutput = output
            return Self.run([gzip, tool], tool: tool, between: pipe, cancellation: cancellation)
        }

        guard outcome == .succeeded else {
            try? FileManager.default.removeItem(at: partial)
            return outcome
        }
        // `rename` replaces in one step, unlike removing the old file first.
        guard rename(partial.path, outputURL.path) == 0 else {
            try? FileManager.default.removeItem(at: partial)
            return .failed(.cannotWrite(path: outputURL.path))
        }
        return .succeeded
    }

    /// `dump`, but when it fails with stored routines and events, once more without them:
    /// they take privileges an application's account rarely has, and the tables are worth
    /// having. `missingRoutines` is then why they aren't there.
    public func dumpWithRoutinesIfAllowed(
        engine: DatabaseKind, binaryPath: String, connection: DumpConnection, options: DumpOptions,
        to outputURL: URL, cancellation: Cancellation = Cancellation()
    ) async -> (outcome: Outcome, missingRoutines: Failure?) {
        func run(_ options: DumpOptions) async -> Outcome {
            await dump(engine: engine, binaryPath: binaryPath, connection: connection, options: options,
                       to: outputURL, cancellation: cancellation)
        }
        let outcome = await run(options)
        // Only what the tool itself objected to can be down to the routines.
        guard engine.isMySQLFamily, options.includeRoutines, options.includeStructure,
              options.tables.allSatisfy(\.isEmpty), case .failed(let failure) = outcome, case .tool = failure
        else { return (outcome, nil) }
        var rest = options
        rest.includeRoutines = false
        let second = await run(rest)
        return (second, second == .succeeded ? failure : nil)
    }

    public static func partialURL(for outputURL: URL) -> URL {
        outputURL.deletingLastPathComponent().appendingPathComponent(".\(outputURL.lastPathComponent).partial")
    }

    /// Restores a dump. Plain files are handed to the tool (psql `-f`, pg_restore) or
    /// piped on stdin (mysql); gzipped files stream through `gzip -dc`.
    public func restore(engine: DatabaseKind, binaryPath: String, connection: DumpConnection,
                        input: RestoreInput, from fileURL: URL, options: RestoreOptions,
                        cancellation: Cancellation = Cancellation()) async -> Outcome {
        let client = DumpClient(engine: engine, version: await version(binaryPath: binaryPath))
        guard DumpTool.canVerify(client: client, connection: connection) else { return .failed(.cannotVerifyServer) }
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: binaryPath)
        tool.arguments = RestoreTool.arguments(client: client, connection: connection, input: input,
                                               filePath: fileURL.path, options: options)
        tool.environment = Self.environment(RestoreTool.environment(client: client, connection: connection))
        // psql prints a line per statement nobody reads.
        tool.standardOutput = FileHandle.nullDevice

        return await Self.offPool {
            guard let file = try? FileHandle(forReadingFrom: fileURL) else {
                return .failed(.cannotRead(path: fileURL.path))
            }
            defer { try? file.close() }
            guard input == .gzippedSQL else {
                // psql and pg_restore open the file themselves.
                tool.standardInput = client == .postgres ? FileHandle.nullDevice : file
                return Self.run([tool], tool: tool, cancellation: cancellation)
            }
            // The database can't tell a file cut short from one that ends there and would
            // keep the first half, so find out before anything is written.
            let check = Self.gzip(["-t", fileURL.path])
            switch Self.run([check], tool: check, cancellation: cancellation) {
            case .succeeded: break
            case .cancelled: return .cancelled
            case .failed: return .failed(.damagedFile)
            }
            let gunzip = Self.gzip(["-dc", fileURL.path])
            let pipe = Pipe()
            gunzip.standardOutput = pipe
            tool.standardInput = pipe
            return Self.run([gunzip, tool], tool: tool, between: pipe, cancellation: cancellation)
        }
    }

    // MARK: - Processes

    private static func gzip(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        return process
    }

    private static func environment(_ extra: [String: String]) -> [String: String] {
        ProcessInfo.processInfo.environment.merging(extra) { $1 }
    }

    /// Waiting for a process blocks, which the cooperative pool has no threads to spare for.
    private static func offPool(_ work: @escaping @Sendable () -> Outcome) async -> Outcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    /// Runs the processes to their end; `tool` is the one whose complaint counts.
    private static func run(_ processes: [Process], tool: Process, between pipe: Pipe? = nil,
                            cancellation: Cancellation) -> Outcome {
        let errors = Pipe()
        tool.standardError = errors
        // Registered before starting, so that a Stop can't slip in between.
        guard processes.allSatisfy(cancellation.register) else { return .cancelled }
        var started: [Process] = []
        do {
            for process in processes {
                try cancellation.start(process)
                started.append(process)
            }
        } catch {
            for process in started { process.terminate() }
            return .failed(.cannotStart(error.localizedDescription))
        }
        // Our copies of the ends: with them open, neither side learns the other is gone.
        try? pipe?.fileHandleForWriting.close()
        try? pipe?.fileHandleForReading.close()

        let complaint = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        for process in processes { process.waitUntilExit() }
        if cancellation.isCancelled { return .cancelled }
        guard tool.terminationStatus == 0 else {
            return .failed(complaint.isEmpty ? .exitCode(tool.terminationStatus) : .tool(complaint))
        }
        if let other = processes.first(where: { $0.terminationStatus != 0 }) {
            return .failed(.exitCode(other.terminationStatus))
        }
        return .succeeded
    }
}
