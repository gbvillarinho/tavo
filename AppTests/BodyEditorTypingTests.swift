import AppKit
import SwiftUI
import Testing
@testable import Tavo

/// Types into the real body field, hosted in a window and bound the way `BodyEditor` binds it (the text
/// read when the view renders, written back through a setter), letting SwiftUI update between keystrokes.
/// No variable names are offered: the completion list would run its own event loop, which a test process can't.
@MainActor
@Observable
private final class BodyBox {
    var text = ""
}

@MainActor
private struct Host: View {
    let box: BodyBox

    var body: some View {
        let text = box.text
        TemplateTextView(text: Binding(get: { text }, set: { box.text = $0 }), multiline: true, accessibilityLabel: "Request body",
                         info: { _ in TokenInfo(status: .resolved, summary: "") }, names: [], code: .json)
            .frame(width: 400, height: 300)
    }
}

@MainActor
private final class Harness {
    let box = BodyBox()
    let window: NSWindow
    var textView: TemplateNSTextView!

    init() throws {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: Host(box: box))
        settle()
        textView = try #require(Self.find(in: window.contentView!))
        window.makeFirstResponder(textView)
    }

    /// Lets SwiftUI apply the binding's change and call updateNSView, as between two keystrokes.
    func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func type(_ characters: String) {
        for character in characters {
            switch character {
            case "\n": textView.insertNewline(nil)
            case "\u{8}": textView.deleteBackward(nil)
            case "\t": textView.insertTab(nil)
            default: textView.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            settle()
        }
    }

    /// A dead key (US International `"` or `'`), then the key that resolves it, as the input method does.
    func typeDeadKey(_ dead: String, then next: String, producing result: String) {
        textView.setMarkedText(dead, selectedRange: NSRange(location: (dead as NSString).length, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
        textView.insertText(result, replacementRange: NSRange(location: NSNotFound, length: 0))
        settle()
    }

    /// The text with `|` at the cursor.
    var marked: String {
        let text = textView.string as NSString
        let cursor = textView.selectedRange()
        return text.replacingCharacters(in: NSRange(location: NSMaxRange(cursor), length: 0), with: "|")
    }

    private static func find(in view: NSView) -> TemplateNSTextView? {
        if let found = view as? TemplateNSTextView { return found }
        for subview in view.subviews { if let found = find(in: subview) { return found } }
        return nil
    }
}

@MainActor
struct BodyEditorTypingTests {
    @Test func typingAnObjectKeepsEveryCharacterAndTheCursor() throws {
        let harness = try Harness()
        // Typed as a person would with the closers that appear: each closing character types over its pair.
        harness.type("{\n\"name\": \"Ada\",\n\"tags\": [\"a\", \"b\"]")
        #expect(harness.marked == "{\n  \"name\": \"Ada\",\n  \"tags\": [\"a\", \"b\"]|\n}")
        #expect(harness.box.text == harness.textView.string)
    }

    @Test func quotesStayOnTheirLine() throws {
        let harness = try Harness()
        harness.type("{\n\"")
        #expect(harness.marked == "{\n  \"|\"\n}")
        harness.type("id\"")
        #expect(harness.marked == "{\n  \"id\"|\n}")
    }

    /// Brazilian and US International: `"` waits for the next key and arrives composed with it.
    @Test func deadKeyQuotesPairAndTypeOverLikeTypedOnes() throws {
        let harness = try Harness()
        harness.type("{\n")
        harness.typeDeadKey("\"", then: "n", producing: "\"n")
        #expect(harness.marked == "{\n  \"n|\"\n}")
        harness.type("ame")
        harness.typeDeadKey("\"", then: " ", producing: "\"")
        #expect(harness.marked == "{\n  \"name\"|\n}")
        harness.type(": ")
        harness.typeDeadKey("\"", then: " ", producing: "\"")
        #expect(harness.marked == "{\n  \"name\": \"|\"\n}")
        #expect(harness.box.text == harness.textView.string)
    }

    @Test func deadKeyLettersAreLeftToTheInputMethod() throws {
        let harness = try Harness()
        harness.type("{\"")
        harness.typeDeadKey("\"", then: "a", producing: "ä")
        #expect(harness.marked == "{\"ä|\"}")
    }

    @Test func bracesSurviveFastEditsAndUndo() throws {
        let harness = try Harness()
        harness.type("{")
        #expect(harness.marked == "{|}")
        harness.type("\n")
        #expect(harness.marked == "{\n  |\n}")
        // One indentation level, the line break, then the brace: the closer stays.
        harness.type("\u{8}\u{8}\u{8}")
        #expect(harness.marked == "|\n}")
        harness.textView.undoManager?.undo()
        harness.settle()
        #expect(harness.textView.string.contains("{"))
        #expect(harness.box.text == harness.textView.string)
    }

    @Test func bracesTypedInsideAStringAddNothingElse() throws {
        let harness = try Harness()
        // Before a quote nothing is added: `{{` there starts a reference, which completion closes.
        harness.type("{\"url\": \"{{")
        #expect(harness.marked == "{\"url\": \"{{|\"}")
    }
}
