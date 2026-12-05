import Foundation
import Testing
@testable import Tavo

/// The body editor's typing aids, applied to text with `|` marking the cursor (or `|…|` the selection).
struct CodeEditingTests {
    private func split(_ marked: String) -> (String, NSRange) {
        let parts = marked.components(separatedBy: "|")
        let text = parts.joined()
        let start = (parts[0] as NSString).length
        return (text, NSRange(location: start, length: parts.count == 3 ? (parts[1] as NSString).length : 0))
    }

    private func result(_ marked: String, _ edit: (String, NSRange) -> CodeEdit?) -> String? {
        let (text, selection) = split(marked)
        guard let change = edit(text, selection) else { return nil }
        let edited = (text as NSString).replacingCharacters(in: change.range, with: change.replacement) as NSString
        let end = NSMaxRange(change.selection)
        if change.selection.length == 0 { return edited.replacingCharacters(in: NSRange(location: end, length: 0), with: "|") }
        return (edited.replacingCharacters(in: NSRange(location: end, length: 0), with: "|") as NSString)
            .replacingCharacters(in: NSRange(location: change.selection.location, length: 0), with: "|")
    }

    private func typing(_ character: String, _ marked: String) -> String? {
        result(marked) { CodeEditing.insert(character, in: $0, selection: $1) }
    }

    @Test func openingBracketsAndQuotesCloseThemselves() {
        #expect(typing("{", "|") == "{|}")
        #expect(typing("[", #"{"a": |}"#) == #"{"a": [|]}"#)
        #expect(typing("\"", "{|}") == #"{"|"}"#)
        // Before a line break too, not only at the end of the text.
        #expect(typing("{", "|\n}") == "{|}\n}")
        #expect(typing("\"", "{\n  |\n}") == "{\n  \"|\"\n}")
        #expect(typing("[", "|\r\n") == "[|]\r\n")
        // Two braces make a variable reference, closed as well, also inside a string.
        #expect(typing("{", "{|}") == "{{|}}")
        #expect(typing("{", #""{|}""#) == #""{{|}}""#)
    }

    @Test func noCloserBeforeAWordOrForAnApostropheOrEscape() {
        #expect(typing("{", "|abc") == nil)
        #expect(typing("\"", "it|") == nil)
        #expect(typing("\"", #"\|"#) == nil)
    }

    @Test func typingAClosingCharacterSkipsTheOneAlreadyThere() {
        #expect(typing("}", "{|}") == "{}|")
        #expect(typing("\"", #""abc|""#) == #""abc"|"#)
        #expect(typing("\"", #""a\|""#) == nil)
    }

    @Test func aSelectionIsWrappedAndStaysSelected() {
        #expect(typing("\"", "|abc|") == #""|abc|""#)
        #expect(typing("[", "|1, 2|") == "[|1, 2|]")
    }

    @Test func aClosingBracketOnABlankLineGoesBackOneLevel() {
        #expect(typing("}", "{\n  \"a\": 1\n  |") == "{\n  \"a\": 1\n}|")
        #expect(typing("]", "  [\n    1\n    |") == "  [\n    1\n  ]|")
    }

    @Test func returnKeepsIndentationAndOpensEmptyPairs() {
        let newline: (String, NSRange) -> CodeEdit? = { CodeEditing.newline(in: $0, selection: $1) }
        #expect(result("{|}", newline) == "{\n  |\n}")
        #expect(result("  \"a\": [|]", newline) == "  \"a\": [\n    |\n  ]")
        #expect(result("{|", newline) == "{\n  |")
        #expect(result("  \"a\": 1,|", newline) == "  \"a\": 1,\n  |")
        #expect(result("  \"a\": |1|", newline) == "  \"a\": \n  |")
    }

    @Test func backspaceRemovesAnEmptyPairAndOneIndentationLevel() {
        let delete: (String, NSRange) -> CodeEdit? = { CodeEditing.deleteBackward(in: $0, selection: $1) }
        #expect(result("{|}", delete) == "|")
        #expect(result(#"["|"]"#, delete) == "[|]")
        #expect(result("{\n    |", delete) == "{\n  |")
        #expect(result("{\n   |", delete) == "{\n  |")
        #expect(result("ab|", delete) == nil)
    }

    @Test func tabIndentsAndShiftTabOutdentsSelectedLines() {
        #expect(result("a|", { CodeEditing.indent(in: $0, selection: $1) }) == "a  |")
        #expect(result("|a\nb|\nc", { CodeEditing.indent(in: $0, selection: $1) }) == "|  a\n  b|\nc")
        #expect(result("|    a\n  b\n|c", { CodeEditing.outdent(in: $0, selection: $1) }) == "|  a\nb|\nc")
        #expect(result("x|", { CodeEditing.outdent(in: $0, selection: $1) }) == "|x|")
    }
}
