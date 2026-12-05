import AppKit
import SwiftUI

/// Tokenization runs with the body preview, away from the main actor. Only validated JSON is colored.
nonisolated struct JSONToken: Sendable, Equatable {
    enum Kind: Sendable, Equatable { case key, string, number, literal }
    let range: NSRange
    let kind: Kind

    static func scan(_ text: String) -> [JSONToken] {
        let pattern = #"\"(?:\\.|[^\"\\])*\"\s*:|\"(?:\\.|[^\"\\])*\"|-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?|\b(?:true|false|null)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
            let value = source.substring(with: match.range)
            let kind: Kind
            if value.first == "\"" { kind = value.last == ":" ? .key : .string }
            else if value == "true" || value == "false" || value == "null" { kind = .literal }
            else { kind = .number }
            return JSONToken(range: match.range, kind: kind)
        }
    }
}

/// Read-only selectable text, using AppKit's native find bar and scroll view.
struct TextViewer: NSViewRepresentable {
    let text: String
    let tokens: [JSONToken]
    let wrap: Bool

    final class Coordinator { var tokens: [JSONToken] = [] }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        let textView = scrollView.documentView as! NSTextView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 10)
        textView.setAccessibilityLabel("Response body")
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let textView = scrollView.documentView as! NSTextView
        if textView.string != text || context.coordinator.tokens != tokens {
            context.coordinator.tokens = tokens
            let storage = textView.textStorage!
            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular),
                .foregroundColor: NSColor.textColor
            ]))
            for token in tokens {
                let color: NSColor
                switch token.kind {
                case .key: color = .systemBlue
                case .string: color = .systemGreen
                case .number: color = .systemOrange
                case .literal: color = .systemPurple
                }
                storage.addAttribute(.foregroundColor, value: color, range: token.range)
            }
        }
        scrollView.hasHorizontalScroller = !wrap
        textView.isHorizontallyResizable = !wrap
        textView.textContainer?.widthTracksTextView = wrap
        textView.textContainer?.containerSize = NSSize(width: wrap ? scrollView.contentSize.width : .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        if wrap { textView.frame.size.width = scrollView.contentSize.width }
        else { textView.frame.size.width = max(scrollView.contentSize.width, textView.layoutManager?.usedRect(for: textView.textContainer!).width ?? 0) }
    }
}
