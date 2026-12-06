import AppKit

/// Colors of the code surfaces (the request body editor and the response body). They follow the
/// app's appearance; the dark syntax colors are Vesper's (github.com/raunofreiberg/vesper).
enum CodeTheme {
    static let background = NSColor.textBackgroundColor
    static let foreground = NSColor.textColor
    /// Keys, numbers and booleans.
    static let key = dynamic(light: NSColor(srgbHex: 0xA0490A), dark: NSColor(srgbHex: 0xFFC799))
    static let string = dynamic(light: NSColor(srgbHex: 0x0A7A62), dark: NSColor(srgbHex: 0x99FFE4))
    /// Brackets.
    static let punctuation = NSColor.secondaryLabelColor
    static let lineNumber = NSColor.tertiaryLabelColor
    static let currentLineNumber = NSColor.secondaryLabelColor
    static let currentLine = dynamic(light: NSColor.black.withAlphaComponent(0.035), dark: NSColor.white.withAlphaComponent(0.045))
    static let matchingBracket = dynamic(light: NSColor.black.withAlphaComponent(0.12), dark: NSColor.white.withAlphaComponent(0.16))
    static let border = NSColor.separatorColor

    static func color(for kind: JSONToken.Kind) -> NSColor {
        switch kind {
        case .key, .number, .boolean: key
        case .string: string
        case .null: foreground
        case .punctuation: punctuation
        }
    }

    static var font: NSFont { .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }

    private static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }
}

private extension NSColor {
    convenience init(srgbHex hex: UInt32) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// The scroll view of a code surface: rounded border, line numbers and editor-style composition.
final class CodeScrollView: NSScrollView {
    /// Call once the text view is the document view.
    func configure(_ textView: NSTextView) {
        drawsBackground = true
        backgroundColor = CodeTheme.background
        borderType = .noBorder
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        updateBorder()
        textView.drawsBackground = true
        textView.backgroundColor = CodeTheme.background
        textView.textColor = CodeTheme.foreground
        textView.font = CodeTheme.font
        textView.insertionPointColor = CodeTheme.foreground
        // A dead key or an input method's pending text is underlined, as in code editors, instead of AppKit's highlight block.
        textView.markedTextAttributes = [.underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: CodeTheme.foreground]
        textView.textContainerInset = NSSize(width: 4, height: 6)
        verticalRulerView = LineNumberRuler(textView: textView, scrollView: self)
        hasVerticalRuler = true
        rulersVisible = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorder()
    }

    /// A layer's CGColor doesn't follow the appearance on its own.
    private func updateBorder() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = CodeTheme.border.cgColor }
    }
}

/// Line numbers beside a text view (TextKit 1). A wrapped line is numbered once, on its first row.
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        // Since macOS 14 a view may draw outside its bounds; the background fill would cover the text.
        clipsToBounds = true
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        updateThickness()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(textDidChange), name: NSText.didChangeNotification, object: textView)
        center.addObserver(self, selector: #selector(redraw), name: NSTextView.didChangeSelectionNotification, object: textView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        center.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        textView.postsFrameChangedNotifications = true
        center.addObserver(self, selector: #selector(redraw), name: NSView.frameDidChangeNotification, object: textView)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    @objc private func redraw() { needsDisplay = true }

    @objc private func textDidChange() {
        updateThickness()
        needsDisplay = true
    }

    /// The response body is set without a text change notification, so its viewer calls this.
    func textWasReplaced() { textDidChange() }

    /// Wide enough for the largest line number, with at least two digits so short bodies don't shift.
    private func updateThickness() {
        let lines = Self.lineNumber(in: textView?.string ?? "", at: (textView?.string as NSString?)?.length ?? 0)
        let digits = max(2, String(lines).count)
        let width = ceil(CGFloat(digits) * ("8" as NSString).size(withAttributes: [.font: numberFont]).width) + 20
        if ruleThickness != width { ruleThickness = width }
    }

    private var numberFont: NSFont {
        .monospacedDigitSystemFont(ofSize: textView?.font?.pointSize ?? NSFont.systemFontSize, weight: .regular)
    }

    override func draw(_ dirtyRect: NSRect) {
        CodeTheme.background.setFill()
        bounds.intersection(dirtyRect).fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else { return }
        let text = textView.string as NSString
        let visible = textView.visibleRect
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let caret = textView.selectedRange().location
        let caretLine = textView.selectedRange().length == 0 ? text.lineRange(for: NSRange(location: min(caret, text.length), length: 0)).location : -1

        // shortcut: counts lines from the start on every draw; cache line starts if very large responses scroll slowly.
        var number = Self.lineNumber(in: textView.string, at: characters.location)
        var index = text.lineRange(for: NSRange(location: characters.location, length: 0)).location
        while index < text.length, index <= NSMaxRange(characters) {
            let line = text.lineRange(for: NSRange(location: index, length: 0))
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: index), effectiveRange: nil)
            draw(number, in: fragment, current: index == caretLine)
            number += 1
            index = NSMaxRange(line)
        }
        // The empty last line, after a final line break or in an empty document.
        if layoutManager.extraLineFragmentTextContainer != nil {
            draw(number, in: layoutManager.extraLineFragmentRect, current: caretLine == text.length)
        }
    }

    private func draw(_ number: Int, in fragment: NSRect, current: Bool) {
        guard let textView else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: current ? CodeTheme.currentLineNumber : CodeTheme.lineNumber,
        ]
        let label = String(number) as NSString
        let size = label.size(withAttributes: attributes)
        let top = convert(NSPoint(x: 0, y: fragment.minY + textView.textContainerOrigin.y), from: textView).y
        label.draw(at: NSPoint(x: ruleThickness - size.width - 10, y: top + (fragment.height - size.height) / 2), withAttributes: attributes)
    }

    /// The 1-based number of the line holding `location`. "\r\n", "\n" and a lone "\r" each end a line, as `lineRange(for:)` counts them.
    static func lineNumber(in text: String, at location: Int) -> Int {
        var number = 1
        var previous: UInt16 = 0
        for unit in text.utf16.prefix(location) {
            if unit == 10, previous != 13 { number += 1 } else if unit == 13 { number += 1 }
            previous = unit
        }
        return number
    }
}
