import AppKit

/// Colors of the Vesper theme (github.com/raunofreiberg/vesper), used by the request body editor and the
/// response body. Vesper is dark only, so these surfaces stay dark in Light Mode too.
enum Vesper {
    static let background = NSColor(srgbHex: 0x101010)
    static let foreground = NSColor.white
    /// Keys, numbers and booleans.
    static let orange = NSColor(srgbHex: 0xFFC799)
    static let string = NSColor(srgbHex: 0x99FFE4)
    /// Brackets.
    static let punctuation = NSColor(srgbHex: 0xA0A0A0)
    static let invalid = NSColor(srgbHex: 0xFF8080)
    static let selection = NSColor.white.withAlphaComponent(0x25 / 255)
    static let border = NSColor.white.withAlphaComponent(0.08)

    static func color(for kind: JSONToken.Kind) -> NSColor {
        switch kind {
        case .key, .number, .boolean: orange
        case .string: string
        case .null: foreground
        case .punctuation: punctuation
        }
    }

    /// Dark appearance, background, selection and caret for a code text view and its scroll view.
    @MainActor static func style(_ textView: NSTextView, in scrollView: NSScrollView) {
        scrollView.appearance = NSAppearance(named: .darkAqua)
        scrollView.drawsBackground = true
        scrollView.backgroundColor = background
        scrollView.borderType = .noBorder
        scrollView.wantsLayer = true
        scrollView.layer?.cornerRadius = 6
        scrollView.layer?.borderWidth = 1
        scrollView.layer?.borderColor = border.cgColor
        textView.drawsBackground = true
        textView.backgroundColor = background
        textView.textColor = foreground
        textView.insertionPointColor = foreground
        textView.selectedTextAttributes = [.backgroundColor: selection]
        textView.textContainerInset = NSSize(width: 8, height: 8)
    }
}

private extension NSColor {
    convenience init(srgbHex hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// One change made by the body editor's typing aids: replace `range` with `replacement`, then select `selection`.
nonisolated struct CodeEdit: Equatable {
    var range: NSRange
    var replacement: String
    var selection: NSRange
}

/// Typing aids for the body editor: closing brackets and quotes, typing over a closer, deleting an empty
/// pair, keeping and adding indentation on Return, and Tab / Shift-Tab indentation. Each function returns
/// nil when the keystroke should do what it normally does.
nonisolated enum CodeEditing {
    /// Two spaces, as the response's Pretty format uses.
    static let indentUnit = "  "
    private static let pairs: [Character: Character] = ["{": "}", "[": "]", "(": ")", "\"": "\""]
    /// A new pair opens only before these (or at the end), so typing in front of a word doesn't add a closer.
    /// Listed one by one: in a Swift string literal "\r\n" is a single Character, so `Set("…\r\n…")` would miss "\n".
    private static let closesBefore: Set<Character> = [" ", "\t", "\n", "\r", "\r\n", "}", "]", ")", ",", ":", ";"]

    static func insert(_ typed: String, in text: String, selection: NSRange) -> CodeEdit? {
        guard typed.count == 1, let character = typed.first else { return nil }
        let source = text as NSString
        let next = charAt(source, NSMaxRange(selection))
        let previous = charAt(source, selection.location - 1)

        if selection.length > 0, let closer = pairs[character] {
            // Wrap the selection, keeping it selected.
            let selected = source.substring(with: selection)
            return CodeEdit(range: selection, replacement: "\(character)\(selected)\(closer)",
                            selection: NSRange(location: selection.location + 1, length: selection.length))
        }
        guard selection.length == 0 else { return nil }

        // Type over the closer that is already there.
        if pairs.values.contains(character), next == character, !(character == "\"" && previous == "\\") {
            return CodeEdit(range: NSRange(location: selection.location, length: 0), replacement: "",
                            selection: NSRange(location: selection.location + 1, length: 0))
        }
        if let closer = pairs[character], next.map(closesBefore.contains) ?? true {
            // A quote after a word or a backslash is an apostrophe or an escape, not an opening quote.
            if character == "\"", let previous, previous.isLetter || previous.isNumber || previous == "\\" || previous == "\"" { return nil }
            return CodeEdit(range: selection, replacement: "\(character)\(closer)", selection: NSRange(location: selection.location + 1, length: 0))
        }
        // A closing bracket typed on an otherwise blank line goes back one level.
        if character == "}" || character == "]" {
            let line = lineStart(in: source, at: selection.location)
            let before = source.substring(with: NSRange(location: line, length: selection.location - line))
            if !before.isEmpty, before.allSatisfy({ $0 == " " }) {
                let removed = min(indentUnit.count, before.count)
                return CodeEdit(range: NSRange(location: selection.location - removed, length: removed), replacement: String(character),
                                selection: NSRange(location: selection.location - removed + 1, length: 0))
            }
        }
        return nil
    }

    static func newline(in text: String, selection: NSRange) -> CodeEdit {
        let source = text as NSString
        let line = lineStart(in: source, at: selection.location)
        let indent = String(source.substring(with: NSRange(location: line, length: selection.location - line)).prefix { $0 == " " || $0 == "\t" })
        let previous = lastNonBlank(in: source, from: line, to: selection.location)
        let next = charAt(source, NSMaxRange(selection))
        guard let previous, previous == "{" || previous == "[" else {
            return CodeEdit(range: selection, replacement: "\n" + indent, selection: NSRange(location: selection.location + 1 + indent.utf16.count, length: 0))
        }
        let inner = "\n" + indent + indentUnit
        let cursor = NSRange(location: selection.location + inner.utf16.count, length: 0)
        if next == pairs[previous] {
            // Between an empty pair: the closer goes on its own line, back at this line's indentation.
            return CodeEdit(range: selection, replacement: inner + "\n" + indent, selection: cursor)
        }
        return CodeEdit(range: selection, replacement: inner, selection: cursor)
    }

    static func deleteBackward(in text: String, selection: NSRange) -> CodeEdit? {
        guard selection.length == 0, selection.location > 0 else { return nil }
        let source = text as NSString
        if let previous = charAt(source, selection.location - 1), let closer = pairs[previous],
           charAt(source, selection.location) == closer {
            return CodeEdit(range: NSRange(location: selection.location - 1, length: 2), replacement: "",
                            selection: NSRange(location: selection.location - 1, length: 0))
        }
        // In leading spaces, delete back to the previous indentation level.
        let line = lineStart(in: source, at: selection.location)
        let before = source.substring(with: NSRange(location: line, length: selection.location - line))
        guard before.count > 1, before.allSatisfy({ $0 == " " }) else { return nil }
        let removed = before.count % indentUnit.count == 0 ? indentUnit.count : before.count % indentUnit.count
        return CodeEdit(range: NSRange(location: selection.location - removed, length: removed), replacement: "",
                        selection: NSRange(location: selection.location - removed, length: 0))
    }

    /// Tab: one indentation unit at the cursor, or every selected line indented when the selection spans lines.
    static func indent(in text: String, selection: NSRange) -> CodeEdit {
        let source = text as NSString
        let selected = source.substring(with: selection)
        guard selected.contains("\n") else {
            return CodeEdit(range: selection, replacement: indentUnit, selection: NSRange(location: selection.location + indentUnit.utf16.count, length: 0))
        }
        return reindentLines(in: source, selection: selection) { indentUnit + $0 }
    }

    /// Shift-Tab: the lines touched by the selection go back one level.
    static func outdent(in text: String, selection: NSRange) -> CodeEdit {
        reindentLines(in: text as NSString, selection: selection) { line in
            let spaces = line.prefix { $0 == " " }.count
            if spaces > 0 { return String(line.dropFirst(min(spaces, indentUnit.count))) }
            return line.first == "\t" ? String(line.dropFirst()) : line
        }
    }

    private static func reindentLines(in source: NSString, selection: NSRange, _ transform: (String) -> String) -> CodeEdit {
        // A selection ending at the start of a line doesn't include that line.
        let end = selection.length > 0 && charAt(source, NSMaxRange(selection) - 1) == "\n" ? NSMaxRange(selection) - 1 : NSMaxRange(selection)
        let lines = source.lineRange(for: NSRange(location: selection.location, length: end - selection.location))
        let original = source.substring(with: lines)
        let trailingNewline = original.hasSuffix("\n")
        let body = trailingNewline ? String(original.dropLast()) : original
        let replaced = body.split(separator: "\n", omittingEmptySubsequences: false).map { transform(String($0)) }.joined(separator: "\n")
            + (trailingNewline ? "\n" : "")
        return CodeEdit(range: lines, replacement: replaced,
                        selection: NSRange(location: lines.location, length: (replaced as NSString).length - (trailingNewline ? 1 : 0)))
    }

    private static func charAt(_ source: NSString, _ index: Int) -> Character? {
        guard index >= 0, index < source.length else { return nil }
        return Character(source.substring(with: source.rangeOfComposedCharacterSequence(at: index)))
    }

    private static func lineStart(in source: NSString, at index: Int) -> Int {
        source.lineRange(for: NSRange(location: index, length: 0)).location
    }

    private static func lastNonBlank(in source: NSString, from start: Int, to end: Int) -> Character? {
        source.substring(with: NSRange(location: start, length: end - start)).last { $0 != " " && $0 != "\t" }
    }
}
