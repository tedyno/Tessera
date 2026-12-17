import Foundation

/// What it would take to turn `target` into `source`.
public struct SchemaComparison: Sendable, Equatable {
    public enum Change: Sendable, Hashable { case onlyInSource, onlyInTarget, different }

    public enum ObjectKind: Sendable, Hashable { case table, foreignTable, view, materializedView, enumType, sequence }

    public enum ItemKind: Sendable, Hashable {
        case column, primaryKey, foreignKey, unique, check, exclusion, index
        case partitioning, storageEngine, collation, settings
        /// The body of a view, the values of an enum, the parameters of a sequence.
        case definition
        /// The object being a table here and a view there.
        case kind
    }

    /// What about a column differs.
    public enum Facet: Sendable, Hashable { case type, nullability, defaultValue, supply, collation, onUpdate, check }

    /// One difference inside an object that both sides have.
    public struct Item: Sendable, Equatable, Identifiable {
        public var kind: ItemKind
        /// Empty for what there is only one of.
        public var name: String
        public var change: Change
        public var source: String?
        public var target: String?
        public var facets: [Facet] = []
        /// The same definition under another name.
        public var isRenamed = false

        public var id: String { "\(kind)|\(name)|\(change)|\(source ?? "")|\(target ?? "")" }
    }

    /// One table, view, enum or sequence that differs.
    public struct Object: Sendable, Equatable, Identifiable {
        public var kind: ObjectKind
        public var name: SchemaDescription.ObjectName
        public var change: Change
        public var items: [Item]

        var pair: Pair

        public var id: String { "\(kind)|\(name.schema ?? "")|\(name.name)" }

        /// What an object that only one side has is made of, a line for each part.
        public var outline: [String] {
            switch pair {
            case .table(let source, let target):
                guard let table = source ?? target else { return [] }
                if let query = table.query { return [query] }
                return table.columns.map { "\($0.name) \($0.summary)" } + table.constraints.map(\.definition)
                    + table.indexes.map { "\($0.name): \($0.definition)" } + table.options.map(\.value)
            case .enumType(let source, let target): return (source ?? target)?.labels ?? []
            case .sequence(let source, let target): return [(source ?? target)?.definition ?? ""]
            }
        }

        /// The object as `SchemaSyncScript` needs it.
        enum Pair: Sendable, Equatable {
            case table(source: SchemaDescription.Table?, target: SchemaDescription.Table?)
            case enumType(source: SchemaDescription.EnumType?, target: SchemaDescription.EnumType?)
            case sequence(source: SchemaDescription.StandaloneSequence?, target: SchemaDescription.StandaloneSequence?)
        }
    }

    public var source: SchemaDescription
    public var target: SchemaDescription
    /// Only what differs, tables first, by name.
    public var objects: [Object]
    /// How many objects both sides have alike.
    public var identicalCount: Int

    /// `ignoringNames` leaves out indexes and constraints that differ in name alone.
    public init(source: SchemaDescription, target: SchemaDescription, ignoringNames: Bool = false) {
        self.source = source
        self.target = target
        let engine = source.engine
        var objects: [Object] = []
        var identical = 0

        func name(_ name: SchemaDescription.ObjectName) -> [String] { [name.schema ?? "", name.name] }
        func lowercased(_ name: SchemaDescription.ObjectName) -> [String] { [name.schema ?? "", name.name.lowercased()] }
        // MySQL on Windows and macOS folds table names to lower case, Linux doesn't.
        let foldsCase = engine != .postgres

        for (left, right) in Self.paired(source.tables, target.tables,
                                         by: [{ name($0.name) }] + (foldsCase ? [{ lowercased($0.name) }] : [])) {
            let items = left.flatMap { left in right.map { Self.items(left, $0, engine: engine, ignoringNames: ignoringNames) } }
            if items?.isEmpty == true { identical += 1; continue }
            guard let table = left ?? right else { continue }
            objects.append(Object(kind: Self.kind(of: table), name: table.name, change: Self.change(left, right),
                                  items: items ?? [], pair: .table(source: left, target: right)))
        }
        for (left, right) in Self.paired(source.enums, target.enums, by: [{ name($0.name) }]) {
            if let left, let right, left == right { identical += 1; continue }
            guard let type = left ?? right else { continue }
            let items = left.flatMap { left in right.map { right in
                [Item(kind: .definition, name: "", change: .different, source: Self.list(left.labels),
                      target: Self.list(right.labels))]
            } }
            objects.append(Object(kind: .enumType, name: type.name, change: Self.change(left, right),
                                  items: items ?? [], pair: .enumType(source: left, target: right)))
        }
        for (left, right) in Self.paired(source.sequences, target.sequences, by: [{ name($0.name) }]) {
            if let left, let right, left == right { identical += 1; continue }
            guard let sequence = left ?? right else { continue }
            let items = left.flatMap { left in right.map { right in
                [Item(kind: .definition, name: "", change: .different, source: left.definition, target: right.definition)]
            } }
            objects.append(Object(kind: .sequence, name: sequence.name, change: Self.change(left, right),
                                  items: items ?? [], pair: .sequence(source: left, target: right)))
        }
        func rank(_ kind: ObjectKind) -> Int {
            switch kind {
            case .table, .foreignTable: 0
            case .view, .materializedView: 1
            case .enumType: 2
            case .sequence: 3
            }
        }
        self.objects = objects.sorted {
            (rank($0.kind), $0.name.schema ?? "", $0.name.name) < (rank($1.kind), $1.name.schema ?? "", $1.name.name)
        }
        identicalCount = identical
    }

    /// Whether the servers may word the same definition differently: they print it back in
    /// their own way, which changes between major versions and between MySQL and MariaDB.
    public var wordingMayDiffer: Bool {
        func major(_ version: String) -> Substring { version.prefix { $0.isNumber } }
        func isMariaDB(_ version: String) -> Bool { version.localizedCaseInsensitiveContains("mariadb") }
        guard source.engine != .sqlite else { return false }
        return major(source.serverVersion) != major(target.serverVersion)
            || isMariaDB(source.serverVersion) != isMariaDB(target.serverVersion)
    }

    // MARK: Pairing

    /// Matches up elements of both sides: by the first key, what is left over by the
    /// second, and so on. Everything unmatched comes out with one side missing. A key
    /// shared by several elements pairs them in order.
    static func paired<Element, Key: Hashable>(_ left: [Element], _ right: [Element],
                                               by keys: [(Element) -> Key]) -> [(Element?, Element?)] {
        var partner = [Int?](repeating: nil, count: left.count)
        var isTaken = [Bool](repeating: false, count: right.count)
        for key in keys {
            var free: [Key: [Int]] = [:]
            for index in right.indices.reversed() where !isTaken[index] { free[key(right[index]), default: []].append(index) }
            for index in left.indices where partner[index] == nil {
                guard let match = free[key(left[index])]?.popLast() else { continue }
                partner[index] = match
                isTaken[match] = true
            }
        }
        return left.indices.map { (left[$0], partner[$0].map { right[$0] }) }
            + right.indices.filter { !isTaken[$0] }.map { (nil, right[$0]) }
    }

    private static func change<Element>(_ left: Element?, _ right: Element?) -> Change {
        left == nil ? .onlyInTarget : right == nil ? .onlyInSource : .different
    }

    private static func kind(of table: SchemaDescription.Table) -> ObjectKind {
        switch table.kind {
        case .table: .table
        case .foreignTable: .foreignTable
        case .view: .view
        case .materializedView: .materializedView
        }
    }

    private static func list(_ labels: [String]) -> String {
        labels.map { "'\($0)'" }.joined(separator: ", ")
    }

    // MARK: Inside a table

    /// The definition as a key: equal for texts that mean the same.
    private static func key(_ definition: String, engine: DatabaseKind) -> [String] {
        engine == .sqlite ? SQLCanonicalText.canonical(definition) : [definition]
    }

    static func pairedColumns(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table,
                              engine: DatabaseKind) -> [(SchemaDescription.Column?, SchemaDescription.Column?)] {
        paired(source.columns, target.columns, by: [{ engine == .postgres ? $0.name : $0.name.lowercased() }])
    }

    /// Name and definition, then definition, then name: MySQL numbers its own constraint
    /// names (`orders_ibfk_1`), so going by the name first would pair unrelated ones.
    static func pairedIndexes(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table,
                              engine: DatabaseKind) -> [(SchemaDescription.Index?, SchemaDescription.Index?)] {
        paired(source.indexes, target.indexes, by: [
            { [$0.name] + key($0.definition, engine: engine) }, { key($0.definition, engine: engine) }, { [$0.name] },
        ])
    }

    static func pairedConstraints(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table,
                                  engine: DatabaseKind) -> [(SchemaDescription.Constraint?, SchemaDescription.Constraint?)] {
        let kinds: [SchemaDescription.Constraint.Kind] = [.primaryKey, .unique, .foreignKey, .check, .exclusion]
        return kinds.flatMap { kind in
            paired(source.constraints.filter { $0.kind == kind }, target.constraints.filter { $0.kind == kind }, by: [
                { [$0.name ?? ""] + key($0.definition, engine: engine) }, { key($0.definition, engine: engine) },
                // A table has one primary key, and without a name a foreign key is known by its
                // columns. Any other nameless constraint is nobody's counterpart.
                { kind == .primaryKey ? [] : [$0.name ?? (kind == .foreignKey
                    ? $0.definition.components(separatedBy: " REFERENCES ")[0] : "\u{0}" + $0.definition)] },
            ])
        }
    }

    /// `tables` are the ones the columns belong to: a column without a collation of its own
    /// goes by the table's.
    static func facets(_ left: SchemaDescription.Column, _ right: SchemaDescription.Column,
                       in tables: (SchemaDescription.Table, SchemaDescription.Table), engine: DatabaseKind) -> [Facet] {
        func same(_ a: String?, _ b: String?) -> Bool { SQLCanonicalText.isSame(a, b, engine: engine) }
        var facets: [Facet] = []
        if !same(left.type, right.type) { facets.append(.type) }
        if left.isNullable != right.isNullable { facets.append(.nullability) }
        switch (left.supply, right.supply) {
        case (.generated(let a, let isStoredA), .generated(let b, let isStoredB)):
            if !same(a, b) || isStoredA != isStoredB { facets.append(.supply) }
        default:
            if left.supply != right.supply { facets.append(.supply) }
        }
        if !same(left.defaultValue, right.defaultValue) { facets.append(.defaultValue) }
        if left.collation != right.collation,
           left.collation ?? tables.0.collation != right.collation ?? tables.1.collation { facets.append(.collation) }
        if left.onUpdate != right.onUpdate { facets.append(.onUpdate) }
        if !same(left.check, right.check) { facets.append(.check) }
        return facets
    }

    private static func items(_ source: SchemaDescription.Table, _ target: SchemaDescription.Table,
                              engine: DatabaseKind, ignoringNames: Bool) -> [Item] {
        guard source.kind == target.kind else {
            func word(_ table: SchemaDescription.Table) -> String {
                switch table.kind {
                case .table: "TABLE"
                case .foreignTable: "FOREIGN TABLE"
                case .view: "VIEW"
                case .materializedView: "MATERIALIZED VIEW"
                }
            }
            return [Item(kind: .kind, name: "", change: .different, source: word(source), target: word(target))]
        }
        var items: [Item] = []
        // A view's columns follow from its query and from the tables it reads, where the
        // difference is listed already.
        if !source.isView {
            for (left, right) in pairedColumns(source, target, engine: engine) {
                let facets = left.flatMap { left in right.map { Self.facets(left, $0, in: (source, target), engine: engine) } } ?? []
                if left != nil, right != nil, facets.isEmpty { continue }
                items.append(Item(kind: .column, name: (left ?? right)?.name ?? "", change: change(left, right),
                                  source: left?.summary, target: right?.summary, facets: facets))
            }
        }
        for (left, right) in pairedConstraints(source, target, engine: engine) {
            guard let constraint = left ?? right else { continue }
            let kind: ItemKind = switch constraint.kind {
            case .primaryKey: .primaryKey
            case .foreignKey: .foreignKey
            case .unique: .unique
            case .check: .check
            case .exclusion: .exclusion
            }
            let isSame = SQLCanonicalText.isSame(left?.definition, right?.definition, engine: engine)
            items += item(kind, names: (left?.name, right?.name), definitions: (left?.definition, right?.definition),
                          change: change(left, right), isSame: isSame, ignoringNames: ignoringNames)
        }
        for (left, right) in pairedIndexes(source, target, engine: engine) {
            let isSame = SQLCanonicalText.isSame(left?.definition, right?.definition, engine: engine)
            items += item(.index, names: (left?.name, right?.name), definitions: (left?.definition, right?.definition),
                          change: change(left, right), isSame: isSame, ignoringNames: ignoringNames)
        }
        for (left, right) in paired(source.options, target.options, by: [{ $0.kind }]) where left != right {
            let kind: ItemKind = switch (left ?? right)?.kind {
            case .partitioning: .partitioning
            case .storageEngine: .storageEngine
            case .collation: .collation
            case .settings, .viewSecurity, .checkOption, nil: .settings
            }
            items.append(Item(kind: kind, name: "", change: change(left, right), source: left?.value, target: right?.value))
        }
        if !SQLCanonicalText.isSame(source.query, target.query, engine: engine) {
            items.append(Item(kind: .definition, name: "", change: .different, source: source.query, target: target.query))
        }
        return items
    }

    private static func item(_ kind: ItemKind, names: (String?, String?), definitions: (String?, String?),
                             change: Change, isSame: Bool, ignoringNames: Bool) -> [Item] {
        guard change == .different, isSame else {
            return [Item(kind: kind, name: names.0 ?? names.1 ?? "", change: change, source: definitions.0,
                         target: definitions.1)]
        }
        guard names.0 != names.1, !ignoringNames else { return [] }
        return [Item(kind: kind, name: names.0 ?? "", change: .different, source: names.0, target: names.1, isRenamed: true)]
    }
}
