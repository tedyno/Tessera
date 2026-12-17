import AppKit
import DBKit
import SwiftUI

/// The colours SQL is shown in, in the editor and outside it.
enum SQLColors {
    static func color(of kind: SQLHighlighter.Kind) -> NSColor {
        switch kind {
        case .keyword: .systemPink
        case .string: .systemRed
        case .number: .systemBlue
        case .comment: .secondaryLabelColor
        }
    }

    static func coloured(_ sql: String, syntax: SQLSyntax) -> AttributedString {
        var text = AttributedString(sql)
        let whole = NSRange(location: 0, length: sql.utf16.count)
        for span in SQLHighlighter.spans(of: sql, in: whole, syntax: syntax) {
            guard let range = Range(span.range, in: sql), let place = Range(range, in: text) else { continue }
            text[place].foregroundColor = Color(nsColor: color(of: span.kind))
        }
        return text
    }
}
