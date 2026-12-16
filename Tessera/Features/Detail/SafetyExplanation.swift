import DBKit
import Foundation

extension SQLSafety.Risk {
    /// What the statement would do, for the confirmation before it runs.
    var explanation: String {
        switch self {
        case .deleteWithoutWhere: String(localized: "DELETE without WHERE — removes every row in the table.")
        case .updateWithoutWhere: String(localized: "UPDATE without WHERE — rewrites every row in the table.")
        case .drop: String(localized: "DROP — permanently removes the object and its data.")
        case .dropColumn: String(localized: "ALTER … DROP — permanently removes the column or partition and its data.")
        case .truncate: String(localized: "TRUNCATE — empties the table.")
        case .flush: String(localized: "FLUSH — removes every key in the database.")
        }
    }
}
