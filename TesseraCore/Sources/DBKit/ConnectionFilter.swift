import Foundation

/// What the connection picker lists for what was typed, and in what order.
public enum ConnectionFilter {
    /// The connections that have every word of `query` in their name or in the folders
    /// above them, in any order and without regard to case or accents. Those closest to
    /// `currentPath` in the organizer come first, the rest goes by name.
    public static func matches(_ entries: [ConnectionPlace.Entry], query: String,
                               near currentPath: [String]) -> [ConnectionPlace.Entry] {
        let words = folded(query).split(whereSeparator: \.isWhitespace)
        // One name per line, so that a word can't match across two of them.
        let found = words.isEmpty ? entries : entries.filter { entry in
            let text = folded((entry.path + [entry.name]).joined(separator: "\n"))
            return words.allSatisfy { text.contains($0) }
        }
        func closeness(_ entry: ConnectionPlace.Entry) -> Int {
            zip(entry.path, currentPath).prefix { $0 == $1 }.count
        }
        return found.sorted { a, b in
            let (left, right) = (closeness(a), closeness(b))
            if left != right { return left > right }
            let order = a.name.localizedCaseInsensitiveCompare(b.name)
            // Namesakes keep one order, or they would trade places while typing.
            return order == .orderedSame ? a.path.lexicographicallyPrecedes(b.path) : order == .orderedAscending
        }
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
