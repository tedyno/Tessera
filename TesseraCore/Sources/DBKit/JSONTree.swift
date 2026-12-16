import Foundation

/// Parsed JSON as a displayable tree — built once per inspected value, capped so a
/// megabyte of JSON can't stall the inspector. Pure model + parser (no SwiftUI), so
/// the parsing rules are unit-testable.
public struct JSONTreeNode: Identifiable {
    public enum Value: Equatable {
        case string(String)
        case number(String)
        case bool(Bool)
        case null
        case object(count: Int)
        case array(count: Int)
    }

    public let id = UUID()
    /// Key in the parent object, or "[index]" in an array; nil at the root.
    public var key: String?
    public var value: Value
    public var children: [JSONTreeNode] = []

    public init(key: String?, value: Value, children: [JSONTreeNode] = []) {
        self.key = key
        self.value = value
        self.children = children
    }

    public var isContainer: Bool {
        if case .object = value { return true }
        if case .array = value { return true }
        return false
    }

    /// Parses only real containers (a bare string/number isn't worth a tree), and
    /// gives up beyond ~256 KB or a few thousand nodes — the plain text rendering
    /// handles those better than a tree ever would. Returns nil for non-JSON, a
    /// scalar, or an over-budget document.
    public static func parse(_ text: String) -> JSONTreeNode? {
        guard let document = JSONDocument(text) else { return nil }
        switch document {
        case .object, .array: break
        default: return nil
        }
        var budget = 4000
        return build(document, key: nil, budget: &budget)
    }

    /// Nil as soon as the budget runs out: a tree missing some of its nodes would pass
    /// for the whole document.
    private static func build(_ value: JSONDocument, key: String?, budget: inout Int) -> JSONTreeNode? {
        guard budget > 0 else { return nil }
        budget -= 1
        switch value {
        case .object(let members):
            var node = JSONTreeNode(key: key, value: .object(count: members.count))
            // The offset keeps repeated keys in their order.
            for (_, member) in members.enumerated().sorted(by: {
                ($0.element.key, $0.offset) < ($1.element.key, $1.offset)
            }) {
                guard let child = build(member.value, key: member.key, budget: &budget) else { return nil }
                node.children.append(child)
            }
            return node
        case .array(let elements):
            var node = JSONTreeNode(key: key, value: .array(count: elements.count))
            for (index, element) in elements.enumerated() {
                guard let child = build(element, key: "[\(index)]", budget: &budget) else { return nil }
                node.children.append(child)
            }
            return node
        case .number(let text): return JSONTreeNode(key: key, value: .number(text))
        case .bool(let flag): return JSONTreeNode(key: key, value: .bool(flag))
        case .string(let text): return JSONTreeNode(key: key, value: .string(text))
        case .null: return JSONTreeNode(key: key, value: .null)
        }
    }
}
