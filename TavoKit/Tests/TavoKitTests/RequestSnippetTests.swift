import Foundation
import Testing
import TavoKit
import TavoTestSupport

@Suite("Request snippets")
struct RequestSnippetTests {
    /// Runs `command` with /bin/sh, as a user pasting it into a terminal would, and waits for it to end.
    private func runInShell(_ command: String) async throws -> (status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command + " --silent --show-error --output /dev/null"]
        let err = Pipe()
        process.standardError = err
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let stderr = try err.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: stderr, as: UTF8.self))
    }

    @Test func curlCommandSendsWhatTavoWouldSend() async throws {
        let server = try await CaptureServer()
        // Values a shell would otherwise expand or split, a body starting with @ (a file for --data),
        // and rows Tavo doesn't send.
        let body = "@not-a-file {\n  \"quote\": \"it's $HOME `whoami` \\\\ ok\"\n}"
        let request = HTTPRequest(
            method: "PATCH", url: server.baseURL + "/books/1",
            query: [KeyValue(name: "q", value: "a b&c"), KeyValue(name: "off", value: "1", enabled: false)],
            headers: [
                KeyValue(name: "Authorization", value: "Bearer it's-$TOKEN"),
                KeyValue(name: "X-Empty", value: ""),
                KeyValue(name: "X-Disabled", value: "1", enabled: false),
            ],
            body: .text(body, contentType: "application/json")
        )

        let result = try await runInShell(request.snippet(.curl))
        #expect(result.status == 0, "\(result.stderr)")

        let received = try #require(server.requests.first)
        #expect(received.method == "PATCH")
        #expect(received.target == "/books/1?q=a%20b%26c")
        #expect(received.values("Authorization") == ["Bearer it's-$TOKEN"])
        #expect(received.values("X-Empty") == [""])
        #expect(received.values("X-Disabled").isEmpty)
        #expect(received.values("Content-Type") == ["application/json"])
        #expect(received.body == Data(body.utf8))
    }

    @Test func curlHeadUsesHeadOption() async throws {
        let server = try await CaptureServer()
        let result = try await runInShell(HTTPRequest(method: "HEAD", url: server.baseURL + "/").snippet(.curl))
        #expect(result.status == 0, "\(result.stderr)")
        #expect(server.requests.map(\.method) == ["HEAD"])
    }

    @Test func formatsAreReadableOneOptionPerLine() {
        let request = HTTPRequest(
            method: "POST", url: "https://api.example.test/books",
            headers: [KeyValue(name: "Accept", value: "application/json")],
            body: .text(#"{"title":"Dune"}"#, contentType: "application/json")
        )
        #expect(request.snippet(.curl) == """
            curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10 \\
              --url 'https://api.example.test/books' \\
              -H 'Accept: application/json' \\
              -H 'Content-Type: application/json' \\
              --data-raw '{"title":"Dune"}'
            """)
        #expect(request.snippet(.httpie) == """
            http POST 'https://api.example.test/books' \\
              'Accept:application/json' \\
              'Content-Type:application/json' \\
              --raw '{"title":"Dune"}'
            """)
    }

    @Test func plainGetHasNoMethodOption() {
        let request = HTTPRequest(url: "https://api.example.test/books", query: [KeyValue(name: "page", value: "2")])
        #expect(request.snippet(.curl) == "curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10 \\\n  --url 'https://api.example.test/books?page=2'")
        #expect(request.snippet(.httpie) == "http GET 'https://api.example.test/books?page=2'")
    }

    @Test func httpieEmptyAndEqualsLeadingHeaderValues() {
        let request = HTTPRequest(url: "https://api.example.test/", headers: [KeyValue(name: "X-Empty", value: ""), KeyValue(name: "X-Eq", value: "=1")])
        #expect(request.snippet(.httpie) == """
            http GET 'https://api.example.test/' \\
              'X-Empty;' \\
              'X-Eq:\\=1'
            """)
    }

    @Test func unresolvedURLIsWrittenAsTyped() {
        let request = HTTPRequest(url: "{{HOST}}/books", query: [KeyValue(name: "q", value: "x y")])
        #expect(request.snippet(.curl) == "curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10 \\\n  --url '{{HOST}}/books?q=x%20y'")
    }

    @Test func secretsBecomeNamedPlaceholdersWithoutTheirValue() {
        let context = VariableContext(definitions: [
            VariableDefinition(name: "TOKEN", value: .secretText("s3cr3t-value"), source: .global),
            VariableDefinition(name: "HOST", value: .text("https://api.example.test"), source: .global),
        ])
        let request = HTTPRequest(url: "{{HOST}}/me", headers: [KeyValue(name: "Authorization", value: "Bearer {{TOKEN}}")])

        let resolution = context.resolveWithSecretPlaceholders(request, secrets: { _ in .missing })
        let snippet = resolution.display.snippet(.curl)
        #expect(snippet == """
            curl -q --globoff --proto '=http,https' --proto-redir '=http,https' --location --max-redirs 10 \\
              --url 'https://api.example.test/me' \\
              -H 'Authorization: Bearer {{TOKEN}}'
            """)
        #expect(!snippet.contains("s3cr3t-value"))
        // What is sent is unchanged.
        #expect(resolution.request.headers.first?.value == "Bearer s3cr3t-value")
        // Elsewhere secrets are still masked.
        #expect(context.resolve(request, secrets: { _ in .missing }).display.headers.first?.value == "Bearer \(VariableContext.mask)")
    }
}
