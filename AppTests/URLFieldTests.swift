import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// The URL field and the Params table edit the same request: text typed in the field becomes rows,
/// and the field shows rows in a form that sends the same request.
@MainActor
struct URLFieldTests {
    @Test(arguments: [
        ("http://h/p?a=1&a=2&b=", "http://h/p", [["a", "1"], ["a", "2"], ["b", ""]]),
        ("http://h/p?q=a%20b&r=ü", "http://h/p", [["q", "a%20b"], ["r", "ü"]]),
        ("http://h/p?flag", "http://h/p", [["flag", ""]]),
        ("http://h/p?a=b=c", "http://h/p", [["a", "b=c"]]),
        ("http://h/p?a=1#section", "http://h/p#section", [["a", "1"]]),
        ("http://h/p?", "http://h/p", []),
        ("http://h/p?&a=1&&", "http://h/p", [["a", "1"]]),
    ])
    func typedTextBecomesRows(typed: String, url: String, rows: [[String]]) {
        let editor = scratchEditor()
        editor.setDisplayURL(typed)
        #expect(editor.draft.http.url == url)
        #expect(editor.draft.http.query.map { [$0.name, $0.value] } == rows)
        // The field keeps the text exactly as typed.
        #expect(editor.isShown(by: typed))
    }

    @Test func disabledAndBlankRowsSurviveEditingTheURL() {
        let editor = scratchEditor()
        editor.draft.http.query = [
            KeyValue(name: "debug", value: "1", enabled: false),
            KeyValue(name: "a", value: "1"),
            KeyValue(name: "", value: ""),
        ]
        editor.setDisplayURL("http://h/p?a=2&b=3")
        #expect(editor.draft.http.query == [
            KeyValue(name: "debug", value: "1", enabled: false),
            KeyValue(name: "a", value: "2"),
            KeyValue(name: "", value: ""),
            KeyValue(name: "b", value: "3"),
        ])
        #expect(editor.displayURL == "http://h/p?a=2&b=3")
    }

    @Test func aStoredURLThatAlreadyHasAQueryKeepsItsRows() {
        let editor = scratchEditor(url: "http://h/p?x=1")
        editor.draft.http.query = [KeyValue(name: "a", value: "2")]
        #expect(editor.displayURL == "http://h/p?x=1&a=2")
    }

    @Test func rowsFromTheTableAreShownAsTheySend() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let editor = scratchEditor(url: server.baseURL + "/search")
        editor.draft.http.query = [KeyValue(name: "q", value: "R&D #1"), KeyValue(name: "a=b", value: "c")]
        #expect(editor.displayURL == server.baseURL + "/search?q=R%26D %231&a%3Db=c")

        await editor.send()?.value
        // As if the user retyped the URL field as shown.
        editor.setDisplayURL(editor.displayURL)
        await editor.send()?.value

        let targets = server.requests.map(\.target)
        #expect(targets == ["/search?q=R%26D%20%231&a%3Db=c", "/search?q=R%26D%20%231&a%3Db=c"])
    }
}
