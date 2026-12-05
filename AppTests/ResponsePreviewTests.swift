import Foundation
import Testing
@testable import Tavo

struct ResponsePreviewTests {
    @Test func jsonTokensDistinguishKeysEscapesNumbersLiteralsAndBrackets() {
        let source = #"{"name" : "a\\\"b", "list":[-1.5e2, "{x}"], "ready":true, "value":null}"#
        let tokens = JSONToken.scan(source)
        let text = source as NSString
        // A key stops at its quote (the colon isn't colored), and brackets inside strings are part of the string.
        #expect(tokens.map { text.substring(with: $0.range) } == ["{", #""name""#, #""a\\\"b""#, #""list""#, "[", "-1.5e2", #""{x}""#, "]",
                                                                 #""ready""#, "true", #""value""#, "null", "}"])
        #expect(tokens.map(\.kind) == [.punctuation, .key, .string, .key, .punctuation, .number, .string, .punctuation,
                                       .key, .boolean, .key, .null, .punctuation])
    }

    @Test func aStrayQuoteOnlyAffectsItsOwnLine() {
        let source = "{\n  ä\": \"b\",\n  \"t\": [1]\n}"
        let text = source as NSString
        let tokens = JSONToken.scan(source).filter { text.substring(with: $0.range).contains("t") || $0.kind == .number }
        #expect(tokens.map { text.substring(with: $0.range) } == [#""t""#, "1"])
        #expect(tokens.map(\.kind) == [.key, .number])
    }

    @Test func previewLimitsAndNonJSONAreNotHighlighted() async {
        let plain = await BodyPreview.make(body: Data("plain text".utf8), pretty: true)
        #expect(plain.text == "plain text")
        #expect(plain.tokens.isEmpty)
        let invalid = await BodyPreview.make(body: Data([0xff]), pretty: true)
        #expect(invalid.text.isEmpty)
        #expect(invalid.note != nil)
        let large = await BodyPreview.make(body: Data(repeating: 0x20, count: BodyPreview.limit + 1), pretty: true)
        #expect(large.tokens.isEmpty)
        #expect(large.note != nil)
    }
}
