import Foundation

/// The parts in which two versions of one definition differ, word by word, so `12` against
/// `10` stands out of two long lines that are otherwise the same.
public struct WordingDiff: Equatable, Sendable {
    public var source: [Range<String.Index>] = []
    public var target: [Range<String.Index>] = []

    /// Past this many words that differ in place, they are marked as a whole instead of
    /// matched one by one, which takes ever longer.
    static let matchingLimit = 2_000

    /// Empty when the two have nothing in common: marking everything points at nothing.
    public init(source: String, target: String) {
        let a = Self.words(source), b = Self.words(target)
        var start = 0
        while start < a.count, start < b.count, a[start] == b[start] { start += 1 }
        var endA = a.count, endB = b.count
        while endA > start, endB > start, a[endA - 1] == b[endB - 1] { endA -= 1; endB -= 1 }

        var changedA = IndexSet(integersIn: start..<endA), changedB = IndexSet(integersIn: start..<endB)
        if changedA.count <= Self.matchingLimit, changedB.count <= Self.matchingLimit {
            let difference = b[start..<endB].difference(from: a[start..<endA])
            changedA = IndexSet(difference.removals.map { start + Self.offset(of: $0) })
            changedB = IndexSet(difference.insertions.map { start + Self.offset(of: $0) })
        }
        let hasCommonGround = a.indices.contains { !changedA.contains($0) && !Self.isSpace(a[$0]) }
        guard hasCommonGround else { return }
        self.source = Self.ranges(of: changedA, in: a)
        self.target = Self.ranges(of: changedB, in: b)
    }

    private static func offset(of change: CollectionDifference<Substring>.Change) -> Int {
        switch change {
        case .insert(let offset, _, _), .remove(let offset, _, _): offset
        }
    }

    /// Runs of letters, digits and underscores, runs of white space, and every other
    /// character on its own.
    private static func words(_ text: String) -> [Substring] {
        enum Sort { case word, space, sign }
        func sort(_ character: Character) -> Sort {
            if character.isWhitespace { return .space }
            return character.isLetter || character.isNumber || character == "_" ? .word : .sign
        }
        var words: [Substring] = []
        var index = text.startIndex
        while index < text.endIndex {
            let kind = sort(text[index])
            var end = text.index(after: index)
            while kind != .sign, end < text.endIndex, sort(text[end]) == kind { end = text.index(after: end) }
            words.append(text[index..<end])
            index = end
        }
        return words
    }

    private static func isSpace(_ word: Substring) -> Bool { word.allSatisfy(\.isWhitespace) }

    /// Joins neighbours, and what only a space keeps apart, into one mark.
    private static func ranges(of changed: IndexSet, in words: [Substring]) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        for run in changed.rangeView {
            var first = run.lowerBound, last = run.upperBound - 1
            while first < last, isSpace(words[first]) { first += 1 }
            while last > first, isSpace(words[last]) { last -= 1 }
            // A space alone can't be seen, marked or not.
            if first == last, isSpace(words[first]) { continue }
            let range = words[first].startIndex..<words[last].endIndex
            if let previous = ranges.last, first >= 1, isSpace(words[first - 1]),
               words[first - 1].startIndex == previous.upperBound {
                ranges[ranges.count - 1] = previous.lowerBound..<range.upperBound
            } else {
                ranges.append(range)
            }
        }
        return ranges
    }
}
