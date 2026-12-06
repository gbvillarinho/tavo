import AppKit
import SwiftUI
import TavoKit

/// How one `{{name}}` reference is shown in a field.
struct TokenInfo: Equatable {
    enum Status: Equatable {
        case resolved
        case secret
        case problem
    }

    var status: Status
    /// The value (masked when secret) and where it comes from, or what is wrong.
    var summary: String
}

/// The request fields that may contain variable references: the URL, row names and values (single
/// line) and the body (`multiline`). References are underlined (dotted and red when they can't be
/// resolved) with their value and source as a tooltip; typing `{{` offers the variable names;
/// clicking a reference shows its details; the context menu creates a variable from the selection.
struct TemplateTextView: NSViewRepresentable {
    @Binding var text: String
    var multiline = false
    /// Draws the field's own bezel and background. Off where the container draws them (the URL bar, table cells).
    var bordered = true
    var placeholder = ""
    var accessibilityLabel: String
    var info: (String) -> TokenInfo
    var names: [String]
    var onSubmit: () -> Void = {}
    /// Called when the field gains or loses keyboard focus, so a borderless field's container can show it.
    var onFocusChange: ((Bool) -> Void)?
    /// Content of the popover shown when a reference is clicked.
    var details: ((String) -> AnyView)?
    /// The selected text, and how to replace it with a reference once the variable exists.
    var onCreateVariable: ((String, @escaping (String) -> Void) -> Void)?
    /// A multiline code field (the body): code surface, line numbers and typing aids; `.json` also colors JSON.
    var code: CodeStyle?
    /// Offered pasted text first. Returns how to undo what it did if it took the text instead of the field.
    var onPaste: ((String) -> (() -> Void)?)?

    enum CodeStyle: Equatable { case plain, json }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = TemplateNSTextView(usingTextLayoutManager: false)
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.drawsBackground = bordered
        textView.isSingleLine = !multiline
        textView.isCodeEditor = multiline && code != nil
        textView.setAccessibilityLabel(accessibilityLabel)

        let scrollView = textView.isCodeEditor ? CodeScrollView() : NSScrollView()
        scrollView.documentView = textView
        scrollView.borderType = bordered ? .bezelBorder : .noBorder
        scrollView.drawsBackground = bordered
        if multiline {
            scrollView.hasVerticalScroller = true
            textView.isVerticallyResizable = true
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
            (scrollView as? CodeScrollView)?.configure(textView)
        } else {
            // One line that scrolls sideways, like a text field.
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            textView.isHorizontallyResizable = true
            textView.isVerticallyResizable = false
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainerInset = NSSize(width: 2, height: 3)
        }
        textView.string = text
        context.coordinator.highlight(textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? TemplateNSTextView else { return }
        textView.placeholder = placeholder
        textView.setAccessibilityLabel(accessibilityLabel)
        // Not while an accent or dead key is being composed: replacing the text would drop the composition.
        if textView.string != text, !textView.hasMarkedText() {
            let selection = textView.selectedRanges
            textView.string = text
            let length = (text as NSString).length
            textView.selectedRanges = selection.map { NSValue(range: NSIntersectionRange($0.rangeValue, NSRange(location: 0, length: length))) }
        }
        // shortcut: rescans the whole text on every update; incremental highlighting if very large bodies feel slow.
        context.coordinator.highlight(textView)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        multiline ? nil : CGSize(width: proposal.width ?? 200, height: 24)
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSPopoverDelegate {
        var parent: TemplateTextView
        private var highlighted: (text: String, tokens: [TokenInfo], code: CodeStyle?)?

        init(_ parent: TemplateTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? TemplateNSTextView else { return }
            parent.text = textView.string
            if textView.rangeForUserCompletion.location != NSNotFound, !textView.isClosedAtCursor { textView.complete(nil) }
        }

        func textView(_ textView: NSTextView, completions words: [String], forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?) -> [String] {
            let partial = (textView.string as NSString).substring(with: charRange)
            let closing = (textView as? TemplateNSTextView)?.isClosedAtCursor == true ? "" : "}}"
            return parent.names.filter { $0.hasPrefix(partial) }.map { $0 + closing }
        }

        func highlight(_ textView: NSTextView) {
            // Recoloring during composition would strip the marked text's own underline; it runs again when it's committed.
            guard let storage = textView.textStorage, !textView.hasMarkedText() else { return }
            let string = textView.string
            let tokens = Template.tokens(in: string)
            let infos = tokens.map { parent.info($0.name) }
            let code = (textView as? TemplateNSTextView)?.isCodeEditor == true ? parent.code : nil
            if let highlighted, highlighted.text == string, highlighted.tokens == infos, highlighted.code == code { return }
            highlighted = (string, infos, code)

            let full = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.removeAttribute(.underlineStyle, range: full)
            storage.removeAttribute(.toolTip, range: full)
            storage.addAttribute(.foregroundColor, value: code == nil ? NSColor.textColor : CodeTheme.foreground, range: full)
            if code == .json {
                for token in JSONToken.scan(string) { storage.addAttribute(.foregroundColor, value: CodeTheme.color(for: token.kind), range: token.range) }
            }
            for (token, info) in zip(tokens, infos) {
                let range = NSRange(token.range, in: string)
                let problem = info.status == .problem
                let color: NSColor = problem ? .systemRed : .controlAccentColor
                storage.addAttributes([
                    .foregroundColor: color,
                    // The underline style, not only the color, tells resolved and unresolved apart.
                    .underlineStyle: problem ? NSUnderlineStyle([.thick, .patternDot]).rawValue : NSUnderlineStyle.single.rawValue,
                    .toolTip: info.summary,
                ], range: range)
            }
            storage.endEditing()
        }

        func showDetails(for name: String, at rect: NSRect, in view: NSView) {
            guard let details = parent.details else { return }
            let popover = NSPopover()
            popover.behavior = .transient
            popover.delegate = self
            popover.contentViewController = NSHostingController(rootView: details(name).frame(width: 320).padding())
            popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
            // The popover would focus its value field; editing starts on a click or Tab instead, so that
            // Escape closes a popover that was only looked at, and cancels an edit once one has begun.
            popover.contentViewController?.view.window?.makeFirstResponder(nil)
        }

        /// Clicking elsewhere closes the popover without its views disappearing first; ending editing
        /// here lets the value field save what was typed, as it does when it loses focus.
        func popoverWillClose(_ notification: Notification) {
            (notification.object as? NSPopover)?.contentViewController?.view.window?.makeFirstResponder(nil)
        }

        func createVariable(from selection: NSRange, in textView: NSTextView) {
            guard let create = parent.onCreateVariable else { return }
            let selected = (textView.string as NSString).substring(with: selection)
            create(selected) { [weak textView] name in
                guard let textView, NSMaxRange(selection) <= (textView.string as NSString).length,
                      (textView.string as NSString).substring(with: selection) == selected else { return }
                let reference = "{{\(name)}}"
                if textView.shouldChangeText(in: selection, replacementString: reference) {
                    textView.replaceCharacters(in: selection, with: reference)
                    textView.didChangeText()
                }
            }
        }
    }
}

final class TemplateNSTextView: NSTextView {
    weak var coordinator: TemplateTextView.Coordinator?
    var isSingleLine = false
    /// Brackets and quotes close themselves, Return keeps indentation, Tab indents (see `CodeEditing`).
    var isCodeEditor = false
    var placeholder = "" {
        didSet { if placeholder != oldValue { needsDisplay = true } }
    }

    override func insertNewline(_ sender: Any?) {
        if isSingleLine { coordinator?.parent.onSubmit() }
        else if isCodeEditor { apply(CodeEditing.newline(in: string, selection: selectedRange())) }
        else { super.insertNewline(sender) }
    }

    override func insertTab(_ sender: Any?) {
        if isSingleLine { moveFocus(forward: true) }
        else if isCodeEditor { apply(CodeEditing.indent(in: string, selection: selectedRange())) }
        else { super.insertTab(sender) }
    }

    /// In the body, Shift-Tab outdents; Control-Tab still moves focus out of it.
    override func insertBacktab(_ sender: Any?) {
        if isCodeEditor { apply(CodeEditing.outdent(in: string, selection: selectedRange())) } else { moveFocus(forward: false) }
    }

    override func deleteBackward(_ sender: Any?) {
        if isCodeEditor, let edit = CodeEditing.deleteBackward(in: string, selection: selectedRange()) { apply(edit) } else { super.deleteBackward(sender) }
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        guard isCodeEditor else { return }
        needsDisplay = true // the current line's highlight
        highlightMatchingBrackets()
    }

    /// The bracket at the cursor and its partner get a background, kept out of the text (temporary attributes).
    private func highlightMatchingBrackets() {
        guard let layoutManager else { return }
        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: (string as NSString).length))
        guard selectedRange().length == 0, !hasMarkedText(),
              let (open, close) = CodeEditing.matchingBrackets(in: string, at: selectedRange().location) else { return }
        layoutManager.addTemporaryAttribute(.backgroundColor, value: CodeTheme.matchingBracket, forCharacterRange: open)
        layoutManager.addTemporaryAttribute(.backgroundColor, value: CodeTheme.matchingBracket, forCharacterRange: close)
    }

    /// The line with the cursor is shaded while the editor has focus.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard isCodeEditor, window?.firstResponder === self, selectedRange().length == 0,
              let layoutManager, let textContainer else { return }
        let location = selectedRange().location
        let length = (string as NSString).length
        var line: NSRect
        if location >= length, layoutManager.extraLineFragmentTextContainer === textContainer {
            line = layoutManager.extraLineFragmentRect
        } else if length > 0 {
            line = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: min(location, length - 1)), effectiveRange: nil)
        } else { return }
        line.origin.y += textContainerOrigin.y
        line.origin.x = 0
        line.size.width = bounds.width
        CodeTheme.currentLine.setFill()
        line.intersection(rect).fill(using: .sourceOver)
    }

    /// Goes through shouldChangeText and didChangeText, so the change can be undone and reaches the binding.
    private func apply(_ edit: CodeEdit) {
        if edit.range.length > 0 || !edit.replacement.isEmpty {
            guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
            replaceCharacters(in: edit.range, with: edit.replacement)
            didChangeText()
        }
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    /// Tab order through the fields of a table (the Params and Headers rows), which AppKit's key view
    /// loop skips: it stops at the table itself and never enters its rows. Within a table, Tab goes to
    /// the next field in row order; past the last one it leaves the table; arriving at a table from
    /// outside it lands on its first (or, backwards, last) field.
    private func moveFocus(forward: Bool) {
        guard let window else { return }
        if let table = enclosingTable, let fields = Self.fields(in: table), let index = fields.firstIndex(of: self) {
            let next = index + (forward ? 1 : -1)
            if fields.indices.contains(next) {
                window.makeFirstResponder(fields[next])
                return
            }
            window.makeFirstResponder(table)
        }
        if forward { window.selectNextKeyView(nil) } else { window.selectPreviousKeyView(nil) }
        if let table = window.firstResponder as? NSTableView, table !== enclosingTable,
           let fields = Self.fields(in: table), let field = forward ? fields.first : fields.last {
            window.makeFirstResponder(field)
        }
    }

    /// With Full Keyboard Access, Tab from a button (the section tabs) lands on the table itself rather
    /// than on one of these fields; the table's first field (last, with Shift-Tab) takes focus instead.
    /// Only for Tab, so clicking the table's background doesn't move focus.
    private var responderObservation: NSKeyValueObservation?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderObservation = nil
        guard isSingleLine, let window else { return }
        responderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            // A window's first responder only changes on the main thread, where KVO notifies synchronously.
            MainActor.assumeIsolated {
                // Read the event now: by the time the deferred block runs, it is no longer current.
                guard let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 48 else { return }
                let backwards = event.modifierFlags.contains(.shift)
                DispatchQueue.main.async { self?.takeFocusIfTabbedIntoTable(backwards: backwards) }
            }
        }
    }

    private func takeFocusIfTabbedIntoTable(backwards: Bool) {
        guard let window, let table = enclosingTable, window.firstResponder === table,
              let fields = Self.fields(in: table), (backwards ? fields.last : fields.first) === self
        else { return }
        window.makeFirstResponder(self)
    }

    private var enclosingTable: NSTableView? {
        var view = superview
        while let current = view {
            if let table = current as? NSTableView { return table }
            view = current.superview
        }
        return nil
    }

    /// The single-line fields of a table's rows, in row order and left to right within a row.
    private static func fields(in table: NSTableView) -> [TemplateNSTextView]? {
        var fields: [TemplateNSTextView] = []
        for row in 0..<table.numberOfRows {
            guard let rowView = table.rowView(atRow: row, makeIfNecessary: true) else { continue }
            var inRow: [TemplateNSTextView] = []
            collect(in: rowView, into: &inRow)
            fields += inRow.sorted { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }
        }
        return fields.isEmpty ? nil : fields
    }

    private static func collect(in view: NSView, into fields: inout [TemplateNSTextView]) {
        for subview in view.subviews {
            if let field = subview as? TemplateNSTextView, field.isSingleLine { fields.append(field) } else { collect(in: subview, into: &fields) }
        }
    }

    override func paste(_ sender: Any?) {
        if let text = NSPasteboard.general.string(forType: .string), let undo = coordinator?.parent.onPaste?(text) {
            undoManager?.registerUndo(withTarget: self) { _ in undo() }
            undoManager?.setActionName("Paste cURL Command")
            return
        }
        super.paste(sender)
    }

    /// A single-line field takes pasted line breaks as spaces, as a text field does.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        if isCodeEditor, replacementRange.location == NSNotFound, let typed = string as? String {
            if !hasMarkedText() {
                if let edit = CodeEditing.insert(typed, in: self.string, selection: selectedRange()) { return apply(edit) }
            } else if typed.first == "\"", typed.count <= 2 {
                // A dead-key quote (Brazilian, US International) arrives composed with the next key, as `"` or `"n`.
                // Take the pending quote out, then type each character as if typed alone, so the quote pairs too.
                // Other compositions (ä, ã, é) are left to the input method.
                super.insertText("", replacementRange: markedRange())
                for character in typed {
                    if let edit = CodeEditing.insert(String(character), in: self.string, selection: selectedRange()) { apply(edit) }
                    else { super.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
                }
                return
            }
        }
        guard isSingleLine else { return super.insertText(string, replacementRange: replacementRange) }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        super.insertText(text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " "),
                         replacementRange: replacementRange)
    }

    /// Completion applies only to a name being typed after `{{`.
    override var rangeForUserCompletion: NSRange {
        let text = string as NSString
        let cursor = selectedRange().location
        guard selectedRange().length == 0, cursor != NSNotFound else { return NSRange(location: NSNotFound, length: 0) }
        var start = cursor
        while start > 0, let scalar = Unicode.Scalar(text.character(at: start - 1)), Self.isNameCharacter(scalar) { start -= 1 }
        guard start >= 2, text.substring(with: NSRange(location: start - 2, length: 2)) == "{{",
              start < 3 || text.character(at: start - 3) != UInt16(UInt8(ascii: "\\"))
        else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: start, length: cursor - start)
    }

    /// Whether `}}` already follows the cursor, so completion doesn't add another.
    var isClosedAtCursor: Bool {
        let text = string as NSString
        let cursor = selectedRange().location
        return cursor + 2 <= text.length && text.substring(with: NSRange(location: cursor, length: 2)) == "}}"
    }

    private static func isNameCharacter(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || "_.-$".unicodeScalars.contains(scalar))
    }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard event.clickCount == 1, selectedRange().length == 0, let coordinator, let layoutManager, let textContainer else { return }
        let index = selectedRange().location
        for token in Template.tokens(in: string) {
            let range = NSRange(token.range, in: string)
            guard index > range.location, index < NSMaxRange(range) else { continue }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            rect.origin.x += textContainerOrigin.x
            rect.origin.y += textContainerOrigin.y
            coordinator.showDetails(for: token.name, at: rect, in: self)
            return
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if selectedRange().length > 0, coordinator?.parent.onCreateVariable != nil {
            let item = NSMenuItem(title: "Create Variable from Selection…", action: #selector(createVariableFromSelection), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
        }
        return menu
    }

    @objc private func createVariableFromSelection() {
        coordinator?.createVariable(from: selectedRange(), in: self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NSColor.placeholderTextColor,
            .font: font ?? .systemFont(ofSize: NSFont.systemFontSize),
        ]).draw(at: NSPoint(x: textContainerOrigin.x + padding, y: textContainerOrigin.y))
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        let accepted = super.becomeFirstResponder()
        if accepted { reportFocus(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if isCodeEditor { needsDisplay = true }
        if accepted { reportFocus(false) }
        return accepted
    }

    /// Deferred, because focus also moves while SwiftUI is updating views (a field torn down), when state can't change.
    private func reportFocus(_ focused: Bool) {
        DispatchQueue.main.async { [weak self] in self?.coordinator?.parent.onFocusChange?(focused) }
    }
}
