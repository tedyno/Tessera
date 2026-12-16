import Foundation

/// The names MCP clients address connections by. Two connections may share a name, so
/// each gets as much of its place in the organizer as it takes to tell them apart — a
/// statement must never reach a connection other than the one that was named.
public enum MCPConnectionNames {
    public struct Entry: Sendable {
        let id: UUID
        let name: String
        let path: [String]
        let database: String

        public init(id: UUID, name: String, path: [String], database: String) {
            self.id = id
            self.name = name
            self.path = path
            self.database = database
        }
    }

    public static func unique(_ entries: [Entry]) -> [String: UUID] {
        var detail = Array(repeating: 0, count: entries.count)
        while true {
            let groups = Dictionary(grouping: entries.indices) { label(entries[$0], detail: detail[$0]) }
            let clashes = groups.values.filter { $0.count > 1 }.joined()
            guard !clashes.isEmpty else { return groups.compactMapValues { $0.first.map { entries[$0].id } } }
            for index in clashes { detail[index] += 1 }
        }
    }

    private static func label(_ entry: Entry, detail: Int) -> String {
        switch detail {
        case 0: entry.name
        case 1: "\(entry.name) (\(entry.path.last ?? entry.database))"
        case 2: "\(entry.name) (\((entry.path + [entry.database]).joined(separator: " / ")))"
        default: "\(entry.name) (\(entry.id.uuidString))"
        }
    }
}
