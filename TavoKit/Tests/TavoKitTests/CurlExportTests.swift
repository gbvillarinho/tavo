import Foundation
import Testing
import TavoKit
import TavoTestSupport

@Suite("cURL export")
struct CurlExportTests {
    /// Runs `command` with /bin/sh. `home` replaces HOME, so a planted `.curlrc` can be tested.
    func run(_ command: String, home: URL? = nil, prefix: String = "", suffix: String = " --silent --show-error --output /dev/null") throws -> (status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", prefix + command + suffix]
        if let home { process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"] }
        let err = Pipe()
        process.standardError = err
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let stderr = try err.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: stderr, as: UTF8.self))
    }

    /// The arguments the shell passes to `curl`, recorded by a shell function in its place.
    func argv(_ command: String, in directory: URL) throws -> [String] {
        let file = directory.appendingPathComponent("argv-\(UUID().uuidString)")
        _ = try run(command, prefix: "curl() { printf '%s\\0' \"$@\" > '\(file.path)'; }; ", suffix: "")
        return try Data(contentsOf: file).split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func eachValueIsExactlyOneArgument() async throws {
        try await withTemporaryDirectory { directory in
            let hostile = "it's $HOME `id` $(id) \\ \"q\" \n next line -- -X DELETE"
            let request = HTTPRequest(
                method: "PATCH", url: "https://api.example.test/a b",
                headers: [KeyValue(name: "X-Hostile", value: hostile.replacingOccurrences(of: "\n", with: " ")), KeyValue(name: "X-Empty", value: "")],
                body: .text("@/etc/passwd " + hostile, contentType: "text/plain")
            )
            let command = try request.curlCommand().text
            #expect(try argv(command, in: directory) == [
                "-q", "--globoff", "--proto", "=http,https", "--proto-redir", "=http,https", "--location", "--max-redirs", "10",
                "-X", "PATCH", "--url", "https://api.example.test/a%20b",
                "-H", "X-Hostile: " + hostile.replacingOccurrences(of: "\n", with: " "), "-H", "X-Empty;", "-H", "Content-Type: text/plain",
                "--data-raw", "@/etc/passwd " + hostile,
            ])
        }
    }

    @Test func theCommandSendsWhatTavoSendsAndIgnoresTheUsersCurlrc() async throws {
        try await withTemporaryDirectory { directory in
            let server = try await CaptureServer()
            // A planted configuration that would add a header and change the method.
            try Data("header = \"X-Injected: 1\"\nrequest = \"DELETE\"\n".utf8).write(to: directory.appendingPathComponent(".curlrc"))
            let request = HTTPRequest(
                method: "post", url: server.baseURL + "/items/[1-2]/{a,b}",
                query: [KeyValue(name: "q", value: "a b&c")],
                headers: [KeyValue(name: "X-Tag", value: "1"), KeyValue(name: "x-tag", value: "2"), KeyValue(name: "Cookie", value: "a=1"), KeyValue(name: "Cookie", value: "b=2")],
                body: .text(#"{"n":1}"#, contentType: "application/json")
            )
            let result = try run(try request.curlCommand().text, home: directory)
            #expect(result.status == 0, "\(result.stderr)")
            let received = try #require(server.requests.first)
            #expect(server.requests.count == 1, "no URL globbing")
            #expect(received.method == "post", "method case is kept")
            #expect(received.target == "/items/%5B1-2%5D/%7Ba,b%7D?q=a%20b%26c")
            #expect(received.values("X-Injected").isEmpty, "~/.curlrc is not read")
            // Repeated headers are one line, as URLSession sends them.
            #expect(received.values("X-Tag") == ["1, 2"])
            #expect(received.values("Cookie") == ["a=1; b=2"])
            #expect(received.body == Data(#"{"n":1}"#.utf8))
        }
    }

    @Test func requestsTavoCantSendAreRefused() {
        let cases: [HTTPRequest] = [
            HTTPRequest(method: "GET POST", url: "https://api.example.test/"),
            HTTPRequest(url: "https://api.example.test/", headers: [KeyValue(name: "Bad Name", value: "1")]),
            HTTPRequest(url: "https://api.example.test/", headers: [KeyValue(name: "X", value: "a\r\nInjected: 1")]),
            HTTPRequest(url: "https://api.example.test/", headers: [KeyValue(name: "Authorization", value: "a"), KeyValue(name: "authorization", value: "b")]),
            HTTPRequest(url: "https://api.example.test/", body: .text("x", contentType: "text/plain")),
            HTTPRequest(method: "POST", url: "https://api.example.test/", body: .text("a\0b", contentType: "text/plain")),
            HTTPRequest(url: "file:///etc/passwd"),
            HTTPRequest(url: "{{base}}/a\nb"),
        ]
        for request in cases {
            #expect(throws: RequestValidationError.self, "\(request)") { try request.curlCommand() }
        }
    }

    @Test func savedRequestTemplateKeepsReferencesAndLiteralText() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .request(fixture.create)), format: .curl)
            let text = try #require(plan.artifact.text)
            #expect(text.contains("--url '{{base}}/users'"))
            // The escaped `\{{kept}}` is sent as `{{kept}}`, and is not listed as something to fill in.
            #expect(text.contains(#"--data-raw '{"name": "{{name}}", "literal": "{{kept}}"}'"#))
            let note = try #require(plan.findings.first { $0.code == "needs-substitution" })
            #expect(note.message.contains("{{base}}, {{name}}") && !note.message.contains("kept"))
            #expect(plan.findings.contains { $0.code == "literal-braces" })
        }
    }

    @Test func sharedValuesUseOnlySavedDefinitions() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let source = try ExportSource.capture(collection: fixture.root, scope: .request(fixture.getUser), environments: .only([fixture.dev]))
            let plan = try Exporter.plan(source, format: .curl, curl: .sharedValues(environment: fixture.dev))
            let text = try #require(plan.artifact.text)
            #expect(text.contains("--url 'http://localhost:8080/users/42?fields=id,name&tag=a&tag='"))
            // The secret stays a placeholder: nothing reads the Keychain.
            #expect(text.contains("-H 'Authorization: Bearer {{token}}'"))
            #expect(!text.contains("{{$uuid}}"), "one dynamic snapshot is substituted")

            let noEnvironment = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .request(fixture.getUser)), format: .curl,
                                                  curl: .sharedValues(environment: nil))
            #expect(noEnvironment.artifact.text?.contains("https://api.example.test/users/42") == true)
        }
    }

    @Test func curlIsOnlyForOneRequest() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .collection), format: .curl)
            #expect(plan.blockers(allowLossy: true).contains { $0.code == "curl-scope" })
            #expect(!ExportFormat.available(for: .collection).contains(.curl))
        }
    }
}
