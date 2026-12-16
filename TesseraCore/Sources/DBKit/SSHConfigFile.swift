import Foundation

/// How a host is reached when not directly.
public enum SSHProxy: Equatable, Sendable {
    /// The hosts to go through, as `ProxyJump` spells them; none of them for `none`.
    case jump([String])
    /// A program to run instead, which Tessera doesn't do.
    case command(String)
}

/// One `Host` block from an OpenSSH client config, reduced to the directives the
/// tunnel needs.
public struct SSHConfigBlock: Equatable, Sendable {
    public var patterns: [String]
    /// A `Match host` block: its patterns go against the real host name, not the alias.
    public var matchesHostName = false
    public var hostName: String?
    public var user: String?
    public var port: Int?
    public var identityFiles: [String] = []
    public var proxy: SSHProxy?

    public init(patterns: [String], matchesHostName: Bool = false) {
        self.patterns = patterns
        self.matchesHostName = matchesHostName
    }
}

/// The settings an alias resolves to.
public struct SSHConfigResolution: Equatable, Sendable {
    public var hostName: String
    public var user: String?
    public var port: Int?
    /// Every key the file names, in the order ssh tries them.
    public var identityFiles: [String] = []
    public var proxy: SSHProxy?

    public var identityFile: String? { identityFiles.first }

    public init(hostName: String, user: String? = nil, port: Int? = nil) {
        self.hostName = hostName
        self.user = user
        self.port = port
    }
}

/// Reads `~/.ssh/config` so a connection can name a host alias instead of repeating
/// its hostname, user, port, and key. Parsing is pure (and unit-tested); reading
/// files is confined to `loadDefault`.
public enum SSHConfigFile {
    public static let defaultPath = "~/.ssh/config"

    // MARK: Parsing

    /// How deep one file may include another, as in OpenSSH; also what ends a file that
    /// includes itself.
    private static let maxIncludeDepth = 16

    /// Parses config text into its `Host` blocks, in file order. `include` is called
    /// for each `Include` directive and returns the text of the files it names, so
    /// includes are expanded in place (OpenSSH reads them where they appear).
    public static func parse(_ text: String,
                             include: (String) -> [String] = { _ in [] }) -> [SSHConfigBlock] {
        parse(text, within: SSHConfigBlock(patterns: ["*"]), depth: 0, include: include)
    }

    /// `outer` is the block the text continues: what comes before the first `Host` applies
    /// to every host, or to the block the file was included from.
    private static func parse(_ text: String, within outer: SSHConfigBlock, depth: Int,
                              include: (String) -> [String]) -> [SSHConfigBlock] {
        var blocks: [SSHConfigBlock] = []
        var current = SSHConfigBlock(patterns: outer.patterns, matchesHostName: outer.matchesHostName)

        for line in text.split(whereSeparator: \.isNewline) {
            guard let (keyword, rest) = directive(line) else { continue }
            let arguments = arguments(rest)
            guard let value = arguments.first else { continue }

            // The first value wins, within a block as well as between them.
            switch keyword {
            case "host":
                blocks.append(current)
                current = SSHConfigBlock(patterns: arguments)
            case "match":
                blocks.append(current)
                current = matchBlock(arguments)
            case "include":
                blocks.append(current)
                current = SSHConfigBlock(patterns: current.patterns, matchesHostName: current.matchesHostName)
                guard depth < maxIncludeDepth else { continue }
                for included in arguments.flatMap(include) {
                    blocks += parse(included, within: current, depth: depth + 1, include: include)
                }
            case "hostname": current.hostName = current.hostName ?? value
            case "user": current.user = current.user ?? value
            case "port": current.port = current.port ?? Int(value)
            case "identityfile": current.identityFiles.append(value)
            case "proxyjump":
                current.proxy = current.proxy ?? .jump(
                    value.lowercased() == "none" ? [] : value.split(separator: ",").map(String.init))
            case "proxycommand":
                current.proxy = current.proxy ?? proxy(command: arguments, text: rest)
            default:
                continue   // ciphers, agents… are not our business
            }
        }
        blocks.append(current)
        return blocks.filter { $0 != SSHConfigBlock(patterns: $0.patterns, matchesHostName: $0.matchesHostName)
            || !$0.patterns.contains("*") }
    }

    /// `Match` with a condition that can be told from the name; any other one (`exec`,
    /// `localuser`, several at once) matches nothing here.
    private static func matchBlock(_ arguments: [String]) -> SSHConfigBlock {
        let patterns = { arguments[1].split(separator: ",").map(String.init) }
        switch (arguments[0].lowercased(), arguments.count) {
        case ("all", 1): return SSHConfigBlock(patterns: ["*"])
        case ("originalhost", 2): return SSHConfigBlock(patterns: patterns())
        case ("host", 2): return SSHConfigBlock(patterns: patterns(), matchesHostName: true)
        default: return SSHConfigBlock(patterns: [])
        }
    }

    /// `ssh -W %h:%p bastion` is how a jump was written before `ProxyJump` existed.
    private static func proxy(command: [String], text: String) -> SSHProxy {
        if command.first?.lowercased() == "none" { return .jump([]) }
        var host: String?, user: String?, port: String?
        var forwards = false
        var index = 1
        while index < command.count {
            let word = command[index]
            let next = index + 1 < command.count ? command[index + 1] : nil
            switch word {
            case "-W" where next == "%h:%p" || next == "[%h]:%p": forwards = true; index += 1
            case "-l": user = next; index += 1
            case "-p": port = next; index += 1
            case "-q", "-T", "-x", "-a", "-A", "-4", "-6": break
            default:
                guard host == nil, !word.hasPrefix("-") else { return .command(text) }
                host = word
            }
            index += 1
        }
        guard let program = command.first, (program as NSString).lastPathComponent == "ssh", forwards, let host
        else { return .command(text) }
        return .jump([(user.map { "\($0)@" } ?? "") + host + (port.map { ":\($0)" } ?? "")])
    }

    /// Splits `Keyword value` (or `Keyword = value`), lowercasing the keyword.
    private static func directive(_ line: Substring) -> (String, String)? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard !line.hasPrefix("#") else { return nil }
        let keyword = line.prefix { !$0.isWhitespace && $0 != "=" }
        var rest = line.dropFirst(keyword.count).drop(while: \.isWhitespace)
        if rest.first == "=" { rest = rest.dropFirst().drop(while: \.isWhitespace) }
        guard !keyword.isEmpty, !rest.isEmpty else { return nil }
        return (keyword.lowercased(), String(rest))
    }

    /// The words of a value. Quotes keep spaces, and a `#` that starts a word starts a
    /// comment.
    private static func arguments(_ text: String) -> [String] {
        var words: [String] = []
        var word: String?
        var quote: Character?
        for character in text {
            if let open = quote {
                if character == open { quote = nil } else { word?.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
                word = word ?? ""
            } else if character.isWhitespace {
                if let finished = word { words.append(finished) }
                word = nil
            } else if character == "#", word == nil {
                break
            } else {
                word = (word ?? "") + String(character)
            }
        }
        if let word { words.append(word) }
        return words
    }

    // MARK: Resolution

    /// Aliases worth offering in a picker: literal names, no wildcards, no duplicates.
    public static func aliases(in blocks: [SSHConfigBlock]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for block in blocks {
            for pattern in block.patterns
            where !pattern.contains("*") && !pattern.contains("?") && !pattern.hasPrefix("!") {
                if seen.insert(pattern).inserted { result.append(pattern) }
            }
        }
        return result
    }

    /// Resolves `alias` against the blocks. OpenSSH uses the **first** value obtained
    /// for each keyword, so earlier blocks win and later ones only fill gaps. An alias
    /// with no `HostName` resolves to itself, exactly as ssh does.
    public static func resolve(_ alias: String, in blocks: [SSHConfigBlock]) -> SSHConfigResolution {
        var resolution = SSHConfigResolution(hostName: alias)
        var haveHostName = false
        for block in blocks
        where matches(block.matchesHostName ? resolution.hostName : alias, patterns: block.patterns) {
            if !haveHostName, let hostName = block.hostName {
                resolution.hostName = expand(hostName, ["h": alias, "n": alias])
                haveHostName = true
            }
            if resolution.user == nil { resolution.user = block.user }
            if resolution.port == nil { resolution.port = block.port }
            if resolution.proxy == nil { resolution.proxy = block.proxy }
            resolution.identityFiles += block.identityFiles
        }
        let values: [Character: String] = ["h": resolution.hostName, "n": alias, "p": String(resolution.port ?? 22),
                      "r": resolution.user ?? NSUserName(), "u": NSUserName(), "d": NSHomeDirectory()]
        resolution.identityFiles = resolution.identityFiles.contains { $0.lowercased() == "none" }
            ? [] : resolution.identityFiles.map { expand($0, values) }
        return resolution
    }

    /// The hosts to pass through on the way to a resolved one, the nearest first. Each is
    /// looked up in the file too, and the first may itself be behind others.
    public static func jumps(to target: SSHConfigResolution, in blocks: [SSHConfigBlock]) -> [SSHConfigResolution] {
        var seen: Set<String> = []
        return jumps(to: target, in: blocks, seen: &seen)
    }

    /// With `Host *` behind a bastion, the bastion is behind itself as well; a host that
    /// is already on the way isn't gone through again.
    private static func jumps(to target: SSHConfigResolution, in blocks: [SSHConfigBlock],
                              seen: inout Set<String>) -> [SSHConfigResolution] {
        func visit(_ host: SSHConfigResolution) -> Bool {
            seen.insert("\(host.hostName.lowercased()):\(host.port ?? 22)").inserted
        }
        _ = visit(target)
        guard case .jump(let names) = target.proxy else { return [] }
        let hops = names.map { hop($0, in: blocks) }.filter(visit)
        return (hops.first.map { jumps(to: $0, in: blocks, seen: &seen) } ?? []) + hops
    }

    /// `[user@]host[:port]` or the same as an `ssh://` address.
    private static func hop(_ text: String, in blocks: [SSHConfigBlock]) -> SSHConfigResolution {
        var rest = text.trimmingCharacters(in: .whitespaces)[...]
        if rest.lowercased().hasPrefix("ssh://") { rest = rest.dropFirst(6) }
        if rest.hasSuffix("/") { rest = rest.dropLast() }
        var user: String?, port: Int?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at])
            rest = rest[rest.index(after: at)...]
        }
        // More than one colon is an IPv6 address, which needs brackets to carry a port.
        if let colon = rest.lastIndex(of: ":"), let number = Int(rest[rest.index(after: colon)...]),
           rest[..<colon].hasSuffix("]") || !rest[..<colon].contains(":") {
            port = number
            rest = rest[..<colon]
        }
        if rest.hasPrefix("["), rest.hasSuffix("]") { rest = rest.dropFirst().dropLast() }
        var resolution = resolve(String(rest), in: blocks)
        resolution.user = user ?? resolution.user
        resolution.port = port ?? resolution.port
        return resolution
    }

    /// Fills in `%h` and the like; `%%` is a percent sign.
    private static func expand(_ text: String, _ values: [Character: String]) -> String {
        var result = ""
        var characters = text[...]
        while let character = characters.popFirst() {
            guard character == "%", let token = characters.first else { result.append(character); continue }
            characters.removeFirst()
            result += token == "%" ? "%" : values[token] ?? "%\(token)"
        }
        return result
    }

    /// True when `alias` matches the block's pattern list: at least one positive
    /// pattern matches and no negated (`!`) pattern does.
    public static func matches(_ alias: String, patterns: [String]) -> Bool {
        var matched = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if glob(String(pattern.dropFirst()), matches: alias) { return false }
            } else if glob(pattern, matches: alias) {
                matched = true
            }
        }
        return matched
    }

    /// Shell-style match supporting `*` (any run) and `?` (one character).
    public static func glob(_ pattern: String, matches text: String) -> Bool {
        let p = Array(pattern), t = Array(text)
        var pi = 0, ti = 0, star = -1, mark = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                star = pi; mark = ti; pi += 1
            } else if star >= 0 {
                pi = star + 1; mark += 1; ti = mark
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    // MARK: Loading

    /// Reads the user's config, expanding `Include` (paths are relative to `~/.ssh`
    /// and may contain a glob). Returns an empty list when there is no config.
    public static func loadDefault(fileManager: FileManager = .default) -> [SSHConfigBlock] {
        let root = (defaultPath as NSString).expandingTildeInPath
        guard let text = try? String(contentsOfFile: root, encoding: .utf8) else { return [] }
        return parse(text) { pattern in
            expand(include: pattern, fileManager: fileManager)
                .compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
        }
    }

    /// Resolves an `Include` pattern to concrete file paths.
    private static func expand(include pattern: String, fileManager: FileManager) -> [String] {
        let sshDirectory = ("~/.ssh" as NSString).expandingTildeInPath
        var path = (pattern as NSString).expandingTildeInPath
        if !path.hasPrefix("/") { path = (sshDirectory as NSString).appendingPathComponent(path) }

        let directory = (path as NSString).deletingLastPathComponent
        let last = (path as NSString).lastPathComponent
        guard last.contains("*") || last.contains("?") else {
            return fileManager.fileExists(atPath: path) ? [path] : []
        }
        let entries = (try? fileManager.contentsOfDirectory(atPath: directory)) ?? []
        return entries
            .filter { glob(last, matches: $0) }
            .sorted()
            .map { (directory as NSString).appendingPathComponent($0) }
    }
}
