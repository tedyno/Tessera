import Foundation

/// How two schemas differ, as an MCP client reads it.
public struct MCPSchemaComparison: Encodable, Equatable, Sendable {
    public struct Object: Encodable, Equatable, Sendable {
        public let kind: String
        public let schema: String?
        public let name: String
        public let change: String
        /// What differs inside an object both sides have.
        public let differences: [Difference]?
        /// What an object only one side has is made of. Given for objects asked for by
        /// name; for a whole database it would drown the rest.
        public let definition: [String]?
    }

    public struct Difference: Encodable, Equatable, Sendable {
        public let kind: String
        public let name: String?
        public let change: String
        public let source: String?
        public let target: String?
        /// The same definition under another name.
        public let onlyRenamed: Bool?
    }

    public let source: String
    public let target: String
    public let objects: [Object]
    /// Left out when only some objects were asked for.
    public let identicalCount: Int?
    public let note: String?
    /// The SQL that makes the target match the source. Nothing has run it.
    public let script: String?

    /// `selection` is what `selection(_:in:)` made of the names asked for; nil for everything.
    public init(_ comparison: SchemaComparison, selection: Set<String>?, sourceName: String, targetName: String,
                script: String?) {
        source = sourceName
        target = targetName
        objects = comparison.objects.filter { selection?.contains($0.id) ?? true }.map { object in
            let isOnBothSides = object.change == .different
            return Object(kind: "\(object.kind)", schema: object.name.schema, name: object.name.name,
                          change: "\(object.change)",
                          differences: isOnBothSides ? object.items.map(Self.difference) : nil,
                          definition: isOnBothSides || selection == nil ? nil : object.outline)
        }
        identicalCount = selection == nil ? comparison.identicalCount : nil
        note = comparison.wordingMayDiffer
            ? "The servers run different versions, so some definitions may differ in wording alone." : nil
        self.script = script
    }

    private static func difference(_ item: SchemaComparison.Item) -> Difference {
        Difference(kind: "\(item.kind)", name: item.name.isEmpty ? nil : item.name, change: "\(item.change)",
                   source: item.source, target: item.target, onlyRenamed: item.isRenamed ? true : nil)
    }

    /// The ids of the differing objects called one of `names` (`table` or `schema.table`,
    /// in any case); nil for no names. A name neither side knows is an error: no difference
    /// listed would read as no difference found.
    public static func selection(_ names: [String], in comparison: SchemaComparison) throws -> Set<String>? {
        guard !names.isEmpty else { return nil }
        func isCalled(_ object: SchemaDescription.ObjectName, _ name: String) -> Bool {
            let full = object.schema.map { "\($0).\(object.name)" }
            return [object.name, full].contains { $0?.caseInsensitiveCompare(name) == .orderedSame }
        }
        let known = [comparison.source, comparison.target].flatMap { side in
            side.tables.map(\.name) + side.enums.map(\.name) + side.sequences.map(\.name)
        }
        if let missing = names.first(where: { name in !known.contains { isCalled($0, name) } }) {
            throw MCPToolError("“\(missing)” is on neither side.")
        }
        return Set(comparison.objects.filter { object in names.contains { isCalled(object.name, $0) } }.map(\.id))
    }
}
