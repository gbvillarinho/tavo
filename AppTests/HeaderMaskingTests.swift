import Testing
import TavoKit
@testable import Tavo

/// The response inspector's Headers tab: credentials are hidden until the user reveals them.
@MainActor
struct HeaderMaskingTests {
    @Test("Credential headers are masked by default and shown on reveal", arguments: [
        // Request headers sent.
        HeaderField(name: "Authorization", value: "Bearer s3cr3t"),
        HeaderField(name: "Proxy-Authorization", value: "Basic dXNlcjpwYXNz"),
        HeaderField(name: "Cookie", value: "session=abc123"),
        HeaderField(name: "X-API-Key", value: "k-123"),
        // Response headers.
        HeaderField(name: "Set-Cookie", value: "session=abc123; HttpOnly"),
        HeaderField(name: "x-auth-token", value: "t-456"),
    ])
    func credentialsAreMasked(field: HeaderField) {
        #expect(!field.displayValue(revealed: false).contains(field.value))
        #expect(field.displayValue(revealed: true) == field.value)
    }

    @Test func ordinaryHeadersAreShownAsReceived() {
        let field = HeaderField(name: "Content-Type", value: "application/json")
        #expect(field.displayValue(revealed: false) == "application/json")
    }
}
