import Foundation

/// A database's structure in enough detail to tell two of them apart. `DatabaseTree`
/// holds what browsing needs and leaves out defaults, type lengths, composite keys,
/// checks and view bodies.
///
/// Definitions are the server's own text with everything that merely says where it came
/// from (database name, table name) taken out, so equal structures read equal.
public struct SchemaDescription: Sendable, Equatable {
    public var engine: DatabaseKind
    /// As the server reports it.
    public var serverVersion: String
    /// Postgres schemas. Empty for engines without a schema layer.
    public var schemas: [String]
    public var tables: [Table]
    public var enums: [EnumType]
    /// Sequences no column owns.
    public var sequences: [StandaloneSequence]

    public init(engine: DatabaseKind, serverVersion: String = "", schemas: [String] = [], tables: [Table] = [],
                enums: [EnumType] = [], sequences: [StandaloneSequence] = []) {
        self.engine = engine
        self.serverVersion = serverVersion
        self.schemas = schemas
        self.tables = tables
        self.enums = enums
        self.sequences = sequences
    }

    /// Anything that answers to a name in the database.
    public struct ObjectName: Sendable, Hashable {
        /// Nil for engines without a schema layer.
        public var schema: String?
        public var name: String

        public init(schema: String? = nil, name: String) {
            self.schema = schema
            self.name = name
        }
    }

    public struct Table: Sendable, Equatable {
        public enum Kind: Sendable, Hashable { case table, foreignTable, view, materializedView }

        public var name: ObjectName
        public var kind: Kind
        public var columns: [Column]
        public var indexes: [Index]
        public var constraints: [Constraint]
        /// Table-wide settings: partitioning, storage engine, collation, `STRICT`.
        public var options: [Option]
        /// The query of a view.
        public var query: String?
        /// The statement that creates it, where the engine keeps or prints one.
        public var createSQL: String?

        public init(name: ObjectName, kind: Kind = .table, columns: [Column] = [], indexes: [Index] = [],
                    constraints: [Constraint] = [], options: [Option] = [], query: String? = nil,
                    createSQL: String? = nil) {
            self.name = name
            self.kind = kind
            self.columns = columns
            self.indexes = indexes
            self.constraints = constraints
            self.options = options
            self.query = query
            self.createSQL = createSQL
        }

        public var isView: Bool { kind == .view || kind == .materializedView }
        var collation: String? { options.first { $0.kind == .collation }?.value }
    }

    public struct Column: Sendable, Equatable {
        /// Where a value comes from when the database supplies it.
        public enum Supply: Sendable, Equatable {
            case identity(always: Bool)
            case serial
            case autoIncrement
            case generated(expression: String, isStored: Bool)
        }

        public var name: String
        public var type: String
        public var isNullable: Bool
        public var defaultValue: String?
        public var supply: Supply?
        /// Nil when it is the type's own.
        public var collation: String?
        /// MySQL's `ON UPDATE CURRENT_TIMESTAMP`.
        public var onUpdate: String?
        /// A check that belongs to the column itself (MariaDB).
        public var check: String?

        public init(name: String, type: String, isNullable: Bool = true, defaultValue: String? = nil,
                    supply: Supply? = nil, collation: String? = nil, onUpdate: String? = nil, check: String? = nil) {
            self.name = name
            self.type = type
            self.isNullable = isNullable
            self.defaultValue = defaultValue
            self.supply = supply
            self.collation = collation
            self.onUpdate = onUpdate
            self.check = check
        }

        /// The column as one line of SQL, its name left out.
        public var summary: String {
            var parts = [type]
            if let collation { parts.append("COLLATE \(collation)") }
            switch supply {
            case .identity(let always): parts.append("GENERATED \(always ? "ALWAYS" : "BY DEFAULT") AS IDENTITY")
            case .serial: parts.append("SERIAL")
            case .autoIncrement: parts.append("AUTO_INCREMENT")
            case .generated(let expression, let isStored):
                parts.append("GENERATED ALWAYS AS (\(expression)) \(isStored ? "STORED" : "VIRTUAL")")
            case nil: break
            }
            if !isNullable { parts.append("NOT NULL") }
            if let defaultValue { parts.append("DEFAULT \(defaultValue)") }
            if let onUpdate { parts.append("ON UPDATE \(onUpdate)") }
            if let check { parts.append("CHECK (\(check))") }
            return parts.joined(separator: " ")
        }
    }

    public struct Index: Sendable, Equatable {
        public var name: String
        /// `UNIQUE`, `FULLTEXT` or nothing.
        public var qualifier: String
        /// What follows the table's name in `CREATE INDEX`.
        public var body: String

        public init(name: String, qualifier: String = "", body: String) {
            self.name = name
            self.qualifier = qualifier
            self.body = body
        }

        public var definition: String { qualifier.isEmpty ? body : "\(qualifier) \(body)" }
    }

    public struct Constraint: Sendable, Equatable {
        public enum Kind: Sendable, Hashable { case primaryKey, foreignKey, unique, check, exclusion }

        public var kind: Kind
        /// Nil where the engine doesn't tell.
        public var name: String?
        /// What follows `CONSTRAINT name`.
        public var definition: String

        public init(kind: Kind, name: String? = nil, definition: String) {
            self.kind = kind
            self.name = name
            self.definition = definition
        }
    }

    public struct Option: Sendable, Equatable {
        public enum Kind: Sendable, Hashable {
            case partitioning, storageEngine, collation, settings
            /// MySQL: whose rights a view runs with, and what may be written through it.
            /// Only when they aren't the default.
            case viewSecurity, checkOption
        }

        public var kind: Kind
        public var value: String

        public init(_ kind: Kind, _ value: String) {
            self.kind = kind
            self.value = value
        }
    }

    public struct EnumType: Sendable, Equatable {
        public var name: ObjectName
        public var labels: [String]

        public init(name: ObjectName, labels: [String]) {
            self.name = name
            self.labels = labels
        }
    }

    public struct StandaloneSequence: Sendable, Equatable {
        public var name: ObjectName
        /// `AS bigint INCREMENT BY 1 …`
        public var definition: String

        public init(name: ObjectName, definition: String) {
            self.name = name
            self.definition = definition
        }
    }
}

public extension DatabaseKind {
    /// Whether comparing the two makes sense: across engine families nearly every type and
    /// default is spelled differently.
    func isComparable(with other: DatabaseKind) -> Bool {
        !isKeyValue && (self == other || isMySQLFamily && other.isMySQLFamily)
    }
}
