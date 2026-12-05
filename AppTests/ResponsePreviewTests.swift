import Foundation
import Testing
@testable import Tavo

struct ResponsePreviewTests {
    @Test func jsonTokensDistinguishKeysEscapesNumbersAndLiterals() {
        let source = #"{"name":"a\\\"b", "count":-1.5e2, "ready":true, "value":null}"#
        let tokens = JSONToken.scan(source)
        let text = source as NSString
        #expect(tokens.map { text.substring(with: $0.range) } == [#""name":"#, #""a\\\"b""#, #""count":"#, "-1.5e2", #""ready":"#, "true", #""value":"#, "null"])
        #expect(tokens.map(\.kind) == [.key, .string, .key, .number, .key, .literal, .key, .literal])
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
