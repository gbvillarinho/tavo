import AppKit
import SwiftUI

/// Tokenization runs with the body preview, away from the main actor; the body editor scans as you type.
nonisolated struct JSONToken: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case key, string, number, boolean, null, punctuation }
    let range: NSRange
    let kind: Kind

    /// Strings come first in the pattern, so brackets inside them are part of the string. A string ends at the
    /// line, as in JSON, so a quote still being typed (or a stray one) can't recolor the lines after it.
    static func scan(_ text: String) -> [JSONToken] {
        let pattern = #"\"(?:\\.|[^\"\\\r\n])*\"(\s*:)?|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?|\b(?:true|false|null)\b|[{}\[\]]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let value = source.substring(with: match.range)
            switch value {
            case _ where value.first == "\"":
                let colon = match.range(at: 1)
                // A key's range stops at its closing quote; the colon isn't colored.
                if colon.location != NSNotFound { return JSONToken(range: NSRange(location: match.range.location, length: colon.location - match.range.location), kind: .key) }
                return JSONToken(range: match.range, kind: .string)
            case "true", "false": return JSONToken(range: match.range, kind: .boolean)
            case "null": return JSONToken(range: match.range, kind: .null)
            case "{", "}", "[", "]": return JSONToken(range: match.range, kind: .punctuation)
            default: return JSONToken(range: match.range, kind: .number)
            }
        }
    }
}

/// Read-only selectable text, using AppKit's native find bar and scroll view.
struct TextViewer: NSViewRepresentable {
    let text: String
    let tokens: [JSONToken]
    let wrap: Bool
    var accessibilityLabel = "Response body"

    final class Coordinator { var tokens: [JSONToken] = [] }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        // TextKit 1, which the line numbers read.
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let scrollView = CodeScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.documentView = textView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        scrollView.configure(textView)
        textView.setAccessibilityLabel(accessibilityLabel)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let textView = scrollView.documentView as! NSTextView
        if textView.string != text || context.coordinator.tokens != tokens {
            context.coordinator.tokens = tokens
            let storage = textView.textStorage!
            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: CodeTheme.font,
                .foregroundColor: CodeTheme.foreground
            ]))
            for token in tokens {
                storage.addAttribute(.foregroundColor, value: CodeTheme.color(for: token.kind), range: token.range)
            }
            (scrollView.verticalRulerView as? LineNumberRuler)?.textWasReplaced()
        }
        scrollView.hasHorizontalScroller = !wrap
        textView.isHorizontallyResizable = !wrap
        textView.textContainer?.widthTracksTextView = wrap
        textView.textContainer?.containerSize = NSSize(width: wrap ? scrollView.contentSize.width : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        if wrap { textView.frame.size.width = scrollView.contentSize.width }
        else { textView.frame.size.width = max(scrollView.contentSize.width, textView.layoutManager?.usedRect(for: textView.textContainer!).width ?? 0) }
    }
}
