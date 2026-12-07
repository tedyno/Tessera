import Foundation

/// One searchable thing in the ⌘K palette: a connection, or a schema, table,
/// column or index inside one. Flat and `Sendable` on purpose — the index is
/// built once on the main actor from the schema trees, and the search then runs
/// over it off the main actor, without the tree graph itself crossing a thread.
public struct SpotlightEntry: Sendable, Hashable {
    public enum Kind: Int, Sendable, Hashable {
        case connection, schema, table, column, index
    }

    public let kind: Kind
    public let profileID: UUID
    public let connectionName: String
    /// Organizer breadcrumb (workspace → … → folder) leading to the connection.
    public let path: [String]
    public let schema: String?
    public let table: String?
    public let column: String?
    public let indexName: String?
    /// The title pre-folded for matching (`SpotlightSearch.fold`). Folding every
    /// candidate per keystroke is most of what the search does, so it is done
    /// once when the index is built.
    public let lowerTitle: String
    /// The folded names of what encloses the entry (organizer path, connection,
    /// schema, table), one per line — see `foldContext`. Any word of a
    /// multi-word query may match here, so "prod users" finds `users` in a
    /// "Prod" connection.
    public let lowerContext: String

    public init(kind: Kind, profileID: UUID, connectionName: String, path: [String],
                schema: String? = nil, table: String? = nil, column: String? = nil,
                indexName: String? = nil, lowerTitle: String, lowerContext: String = "") {
        self.kind = kind
        self.profileID = profileID
        self.connectionName = connectionName
        self.path = path
        self.schema = schema
        self.table = table
        self.column = column
        self.indexName = indexName
        self.lowerTitle = lowerTitle
        self.lowerContext = lowerContext
    }

    /// Folds enclosing names into a `lowerContext`. The newline separator keeps a
    /// query term (which never holds whitespace) from matching across two names.
    public static func foldContext(_ parts: [String]) -> String {
        parts.map(SpotlightSearch.fold).joined(separator: "\n")
    }

    public var title: String {
        switch kind {
        case .connection: connectionName
        case .schema: schema ?? ""
        case .table: table ?? ""
        case .column: column ?? ""
        case .index: indexName ?? ""
        }
    }
}

/// Matching and ranking for the ⌘K palette.
///
/// Pure and free of any UI type, so it can run on a background task over a
/// snapshot of the index: on a machine with a few large schemas cached the index
/// runs to hundreds of thousands of entries, and scanning it takes long enough to
/// drop frames if it happens on the main actor.
public enum SpotlightSearch {
    /// Entries matching `needle`, best matches first, capped at `limit`.
    /// `needle` is expected already folded (`normalize`).
    ///
    /// A title containing the whole needle always matches. A multi-word needle
    /// also matches when every word is in the title or the entry's context and at
    /// least one is in the title — "enelink prod user" finds the `user` table of
    /// the "Enelink Prod" connection, while "enelink prod" alone does not list
    /// every table inside it.
    ///
    /// When nothing matches exactly, a second pass tolerates typos ("eneflink"
    /// finds "Enelink"), so a query that does match is never diluted by
    /// near-misses. Returns early (with whatever it has) once the calling task is
    /// cancelled, since a newer keystroke has made the result moot.
    public static func matches(in entries: [SpotlightEntry], needle: String,
                               limit: Int = 80) -> [SpotlightEntry] {
        guard !needle.isEmpty else { return [] }
        let terms = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        let whole = ByteNeedle(needle)
        let words = terms.map(ByteNeedle.init)
        var hits: [SpotlightEntry] = []
        for (offset, entry) in entries.enumerated() {
            if offset & cancellationStride == 0, Task.isCancelled { return [] }
            let hit = terms.count <= 1 ? whole.isFound(in: entry.lowerTitle)
                                       : isMatch(entry, whole: whole, terms: words)
            if hit { hits.append(entry) }
        }
        if !hits.isEmpty {
            return Array(ranked(hits.map { ($0, 0) }, needle: needle, terms: terms).prefix(limit))
        }

        var query = FuzzyQuery(terms: terms)
        guard query.toleratesTypos else { return [] }
        var near: [(SpotlightEntry, Int)] = []
        for (offset, entry) in entries.enumerated() {
            if offset & cancellationStride == 0, Task.isCancelled { return [] }
            if let distance = query.distance(to: entry) { near.append((entry, distance)) }
        }
        return Array(ranked(near, needle: needle, terms: terms).prefix(limit))
    }

    /// How often the scans check for cancellation (a power of two minus one).
    private static let cancellationStride = 4095

    static func isMatch(_ entry: SpotlightEntry, whole: ByteNeedle, terms: [ByteNeedle]) -> Bool {
        if whole.isFound(in: entry.lowerTitle) { return true }
        var hitsTitle = false
        for term in terms {
            if term.isFound(in: entry.lowerTitle) {
                hitsTitle = true
            } else if !term.isFound(in: entry.lowerContext) {
                return false
            }
        }
        return hitsTitle
    }

    /// What `matches` expects its needle to look like.
    public static func normalize(_ query: String) -> String {
        fold(query.trimmingCharacters(in: .whitespaces))
    }

    /// The one form names and queries are compared in: lowercased and composed
    /// (NFC). Matching is byte-wise, so `é` stored decomposed — as file names
    /// produced on macOS often are — must be brought to the same bytes as the `é`
    /// the user types. The NFC pass is skipped for plain ASCII, which is nearly
    /// every identifier and keeps building a large index cheap.
    public static func fold(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.utf8.allSatisfy({ $0 < 0x80 }) { return lower }
        return lower.precomposedStringWithCanonicalMapping
    }

    /// Fewest typos first (zero for every exact hit), then exact names, then
    /// names that start with the term, then the rest — typing a full table name
    /// should not bury it under columns that merely contain it. With several
    /// words, any one of them (or the whole needle) can be the exact name. Ties
    /// keep a stable kind order and sort by name.
    static func ranked(_ entries: [(SpotlightEntry, Int)], needle: String,
                       terms: [String]) -> [SpotlightEntry] {
        func rank(_ entry: SpotlightEntry) -> Int {
            let title = entry.lowerTitle
            if title == needle || terms.contains(title) { return 0 }
            if title.hasPrefix(needle) || terms.contains(where: { title.hasPrefix($0) }) { return 1 }
            return 2
        }
        return entries.sorted { left, right in
            if left.1 != right.1 { return left.1 < right.1 }
            let (l, r) = (rank(left.0), rank(right.0))
            if l != r { return l < r }
            if left.0.kind != right.0.kind { return left.0.kind.rawValue < right.0.kind.rawValue }
            return left.0.title.localizedCaseInsensitiveCompare(right.0.title) == .orderedAscending
        }.map(\.0)
    }
}

/// A plain byte-wise substring test. `String.contains` compares by Character
/// (grapheme clusters, canonical equivalence), which over a few hundred thousand
/// index entries costs most of a keystroke; names here are already folded to one
/// form (`SpotlightSearch.fold`), so a byte match is what the palette needs.
struct ByteNeedle: Sendable {
    private let bytes: [UInt8]

    init(_ text: String) { bytes = Array(text.utf8) }

    func isFound(in text: String) -> Bool {
        if let found = text.utf8.withContiguousStorageIfAvailable({ search($0) }) { return found }
        return Array(text.utf8).withUnsafeBufferPointer { search($0) }
    }

    private func search(_ haystack: UnsafeBufferPointer<UInt8>) -> Bool {
        let count = bytes.count
        guard count > 0 else { return true }
        guard haystack.count >= count else { return false }
        return bytes.withUnsafeBufferPointer { needle in
            let first = needle[0]
            var start = 0
            let last = haystack.count - count
            while start <= last {
                if haystack[start] == first {
                    var offset = 1
                    while offset < count, haystack[start + offset] == needle[offset] { offset += 1 }
                    if offset == count { return true }
                }
                start += 1
            }
            return false
        }
    }
}

/// `SpotlightSearch.isMatch` with every term allowed a few typos (see
/// `FuzzyTerm`), scored by the typos it took. Titles are checked first, since
/// they are short and decide most entries; context answers are remembered per
/// context, which every column and index of a table shares — so a large schema
/// is scanned about once per table.
struct FuzzyQuery {
    private var terms: [FuzzyTerm]
    private var titleDistances: [Int?]
    private var cachedContext: String?
    private var contextDistances: [Int??]

    init(terms: [String]) {
        self.terms = terms.map(FuzzyTerm.init)
        titleDistances = Array(repeating: nil, count: terms.count)
        contextDistances = Array(repeating: nil, count: terms.count)
    }

    /// False when no word is long enough to be allowed a typo, so a fuzzy pass
    /// would only repeat the exact one.
    var toleratesTypos: Bool { terms.contains { $0.maxEdits > 0 } }

    /// Total typos across the words, or nil when the entry does not match.
    mutating func distance(to entry: SpotlightEntry) -> Int? {
        var anyInTitle = false
        var allInTitle = true
        let titleMask = FuzzyTerm.mask(of: entry.lowerTitle)
        for index in terms.indices {
            let distance = terms[index].distance(in: entry.lowerTitle, mask: titleMask)
            titleDistances[index] = distance
            anyInTitle = anyInTitle || distance != nil
            allInTitle = allInTitle && distance != nil
        }
        guard anyInTitle else { return nil }
        if !allInTitle, cachedContext != entry.lowerContext {
            cachedContext = entry.lowerContext
            for index in contextDistances.indices { contextDistances[index] = nil }
        }
        var total = 0
        for index in terms.indices {
            if let distance = titleDistances[index] {
                total += distance
                continue
            }
            let distance: Int?
            if let cached = contextDistances[index] {
                distance = cached
            } else {
                distance = terms[index].distance(in: entry.lowerContext,
                                                 mask: FuzzyTerm.mask(of: entry.lowerContext))
                contextDistances[index] = .some(distance)
            }
            guard let distance else { return nil }
            total += distance
        }
        return total
    }
}

/// One query word matched with typo tolerance: found when some stretch of the
/// text is within `maxEdits` insertions, deletions, substitutions or adjacent
/// swaps of it (optimal string alignment distance, Sellers-style so the match
/// may start anywhere). Compared per Unicode scalar, not per byte, so a missed
/// háček (`uzivatel` for `uživatel`) is one typo, not two.
///
/// Words under five letters get no slack: the match may start anywhere and drop
/// a letter, so a one-typo "user" would accept any text containing "use" or
/// "ser". Holds its own scratch rows so a pass over a large index does not
/// allocate per entry.
struct FuzzyTerm {
    let maxEdits: Int
    private let exact: ByteNeedle
    private let pattern: [UInt32]
    private var rows: [Int]

    init(_ term: String) {
        exact = ByteNeedle(term)
        pattern = term.unicodeScalars.map(\.value)
        maxEdits = Self.allowedEdits(forLength: pattern.count)
        rows = Array(repeating: 0, count: 3 * (pattern.count + 1))
    }

    static func allowedEdits(forLength length: Int) -> Int {
        switch length {
        case ..<5: 0
        case ..<9: 1
        default: 2
        }
    }

    /// Which scalars occur in `text`, folded into 64 buckets — a cheap superset
    /// test that lets most texts skip the edit-distance table.
    static func mask(of text: String) -> UInt64 {
        var mask: UInt64 = 0
        for scalar in text.unicodeScalars { mask |= 1 << UInt64(scalar.value & 63) }
        return mask
    }

    /// Whether `text` could hold a match at all: an edit changes at most one
    /// pattern position (a swap keeps both letters), so at least
    /// `count - maxEdits` pattern scalars must occur somewhere in it.
    private func mayOccur(inMask mask: UInt64) -> Bool {
        var missing = 0
        for scalar in pattern where mask & (1 << UInt64(scalar & 63)) == 0 {
            missing += 1
            if missing > maxEdits { return false }
        }
        return true
    }

    mutating func isFound(in text: String) -> Bool {
        distance(in: text, mask: Self.mask(of: text)) != nil
    }

    /// The fewest typos any stretch of `text` is away from the word, or nil when
    /// more than `maxEdits`. `mask` must be `mask(of: text)`; callers testing
    /// several words against one text compute it once. A newline in `text` is a
    /// hard boundary (see `SpotlightEntry.foldContext`).
    mutating func distance(in text: String, mask: UInt64) -> Int? {
        if exact.isFound(in: text) { return 0 }
        guard maxEdits > 0, mayOccur(inMask: mask) else { return nil }
        let pattern = self.pattern
        let limit = maxEdits
        let length = pattern.count
        let width = length + 1
        return rows.withUnsafeMutableBufferPointer { row -> Int? in
            // Three columns of the DP table, rotated: two back (for swaps), the
            // previous one, and the one being filled.
            var (twoBack, previous, current) = (0, width, 2 * width)
            for i in 0...length { row[twoBack + i] = i; row[previous + i] = i }
            var previousScalar: UInt32 = 0
            var best = Int.max
            for scalar in text.unicodeScalars.lazy.map(\.value) {
                if scalar == 0x0A {
                    for i in 0...length { row[twoBack + i] = i; row[previous + i] = i }
                    previousScalar = 0
                    continue
                }
                row[current] = 0
                for i in 1...length {
                    let char = pattern[i - 1]
                    var cell = Swift.min(row[previous + i] + 1, row[current + i - 1] + 1,
                                         row[previous + i - 1] + (char == scalar ? 0 : 1))
                    if i > 1, char == previousScalar, pattern[i - 2] == scalar {
                        cell = Swift.min(cell, row[twoBack + i - 2] + 1)
                    }
                    row[current + i] = cell
                }
                best = Swift.min(best, row[current + length])
                (twoBack, previous, current) = (previous, current, twoBack)
                previousScalar = scalar
            }
            return best <= limit ? best : nil
        }
    }
}
