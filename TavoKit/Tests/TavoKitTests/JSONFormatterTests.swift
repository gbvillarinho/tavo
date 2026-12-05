import Foundation
import Testing
import TavoKit

@Suite("JSON pretty view")
struct JSONFormatterTests {
    @Test func keepsKeyOrderNumbersAndEscapesExactly() {
        let body = #"{"z":1,"a":[1.50,-2e10,12345678901234567890],"s":"a,b:{c}\"[d]\\","e":{},"l":[ ],"n":null,"t":true}"#
        #expect(JSONFormatter.prettyPrinted(Data(body.utf8)) == #"""
            {
              "z": 1,
              "a": [
                1.50,
                -2e10,
                12345678901234567890
              ],
              "s": "a,b:{c}\"[d]\\",
              "e": {},
              "l": [],
              "n": null,
              "t": true
            }
            """#)
    }

    @Test func topLevelScalarIsAccepted() {
        #expect(JSONFormatter.prettyPrinted(Data(#""text""#.utf8)) == #""text""#)
    }

    @Test("Invalid JSON is not prettified", arguments: [#"{"a":1"#, "{'a':1}", "<html></html>", ""])
    func invalidJSON(_ text: String) {
        #expect(JSONFormatter.prettyPrinted(Data(text.utf8)) == nil)
    }
}
