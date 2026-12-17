import Foundation

/// One side of a comparison as people know it: by its place in the organizer, its name and
/// its server.
public struct ComparedConnection: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    /// Workspace and folders, from the top.
    public var path: [String]
    public var host: String
    public var port: Int
    public var database: String
    public var isReadOnly: Bool
    /// The palette colour of the connection.
    public var color: String?
    /// Engine and version, once known.
    public var server: String?

    public init(id: UUID, name: String, path: [String] = [], host: String = "", port: Int = 0, database: String = "",
                isReadOnly: Bool = false, color: String? = nil, server: String? = nil) {
        self.id = id
        self.name = name
        self.path = path
        self.host = host
        self.port = port
        self.database = database
        self.isReadOnly = isReadOnly
        self.color = color
        self.server = server
    }

    /// The name with the workspace and folders it is in.
    public var fullName: String { (path + [name]).joined(separator: " / ") }
}

/// What to call the two sides of a comparison.
public enum ComparedSides {
    public struct Titles: Sendable, Equatable {
        public var first: String
        public var second: String
        /// Both have the same name in the same folder, so the server has to tell them apart.
        public var isNameShared: Bool
    }

    public static func titles(_ first: ComparedConnection, _ second: ComparedConnection) -> Titles {
        guard first.fullName == second.fullName else {
            return Titles(first: first.fullName, second: second.fullName, isNameShared: false)
        }
        let ways: [(ComparedConnection) -> String] = [\.host, { "\($0.host):\($0.port)" }, \.database]
        let telling = ways.lazy.map { ($0(first), $0(second)) }.first { $0 != $1 && !$0.isEmpty && !$1.isEmpty }
        return Titles(first: first.fullName + (telling.map { " (\($0.0))" } ?? ""),
                      second: second.fullName + (telling.map { " (\($0.1))" } ?? ""), isNameShared: true)
    }
}
