import Foundation

/// Where a connection sits in the organizer, in as few words as tell it apart. The same
/// name can occur in several workspaces and folders, and so can the folder.
public struct ConnectionPlace: Equatable, Sendable {
    public struct Entry: Sendable {
        public let id: UUID
        let name: String
        let path: [String]

        public init(id: UUID, name: String, path: [String]) {
            self.id = id
            self.name = name
            self.path = path
        }
    }

    /// The deepest folder, with the workspace and whatever is in between if it takes that.
    /// Empty at the top.
    public var label: String
    /// Whether another connection goes by the same name.
    public var isNameShared: Bool

    public init(label: String = "", isNameShared: Bool = false) {
        self.label = label
        self.isNameShared = isNameShared
    }

    public static let separator = " › "

    /// Room for a label in a tab.
    static let labelLimit = 32

    public static func places(of entries: [Entry]) -> [UUID: ConnectionPlace] {
        var places: [UUID: ConnectionPlace] = [:]
        for namesakes in Dictionary(grouping: entries, by: \.name).values {
            var detail = Array(repeating: 0, count: namesakes.count)
            func clashes(_ label: (Int) -> String) -> Set<Int> {
                Set(Dictionary(grouping: namesakes.indices, by: label).values.filter { $0.count > 1 }.joined())
            }
            func label(_ index: Int) -> String {
                wording(namesakes[index].path, detail: detail[index]).joined(separator: separator)
            }
            for _ in 0..<fullDetail {
                for index in clashes(label) { detail[index] += 1 }
            }
            func shortLabel(_ index: Int) -> String {
                shortened(wording(namesakes[index].path, detail: detail[index]), limit: labelLimit)
            }
            // Cutting a name short must not make two of them look the same again.
            let tooShort = clashes(shortLabel)
            for index in namesakes.indices {
                places[namesakes[index].id] = ConnectionPlace(
                    label: tooShort.contains(index) ? label(index) : shortLabel(index),
                    isNameShared: namesakes.count > 1)
            }
        }
        return places
    }

    private static let fullDetail = 2

    /// The folder; then the workspace with it, which is what people tell them apart by;
    /// then everything.
    private static func wording(_ path: [String], detail: Int) -> [String] {
        guard path.count > 1, let first = path.first, let last = path.last else { return path }
        return switch detail {
        case 0: [last]
        case 1: path.count > 2 ? [first, "…", last] : path
        default: path
        }
    }

    /// A path for a tight spot. Its ends say the most, so the middle goes first, and only
    /// then do the names themselves get shorter.
    public static func shortened(_ path: [String], limit: Int) -> String {
        let full = path.joined(separator: separator)
        guard full.count > limit, let first = path.first, let last = path.last else { return full }
        var parts = path
        if path.count > 2 {
            parts = [first, "…", last]
            let short = parts.joined(separator: separator)
            if short.count <= limit { return short }
        }
        guard path.count > 1 else { return abbreviated(first, limit: max(limit, 4)) }
        // The folder comes first, then what is left for the top; a short one leaves more.
        let room = limit - separator.count * (parts.count - 1) - (parts.count - 2)
        let lastRoom = max(min(last.count, max(room * 2 / 3, room - first.count)), 4)
        parts[0] = abbreviated(first, limit: max(room - lastRoom, 4))
        parts[parts.count - 1] = abbreviated(last, limit: lastRoom)
        return parts.joined(separator: separator)
    }

    private static func abbreviated(_ name: String, limit: Int) -> String {
        guard name.count > limit else { return name }
        let head = limit / 2
        return name.prefix(head) + "…" + name.suffix(limit - head - 1)
    }
}
