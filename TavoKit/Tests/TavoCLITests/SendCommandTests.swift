import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Runs the built `tavo` binary as a subprocess, the way a CI job would.
@Suite("tavo send")
struct SendCommandTests {
    struct Result {
        let status: Int32
        let stdout: Data
        let stderr: String
    }

    /// `support` is the private local directory the CLI reads (`local.json`); by default one that doesn't
    /// exist, so the developer's own Tavo state never leaks into a test.
    func tavo(_ arguments: [String], support: URL? = nil, environment: [String: String] = [:]) async throws -> Result {
        let process = Process()
        process.executableURL = TestResources.productsDirectory.appendingPathComponent("tavo")
        process.arguments = arguments
        let isolated = support ?? FileManager.default.temporaryDirectory.appendingPathComponent("TavoTests-absent-\(UUID().uuidString)")
        process.environment = ProcessInfo.processInfo.environment
            .merging(environment) { $1 }
            .merging(["TAVO_SUPPORT_DIRECTORY": isolated.path]) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        // Read before waiting so a large body cannot fill the pipe and block the child.
        async let stdout = out.fileHandleForReading.readToEnd() ?? Data()
        async let stderr = err.fileHandleForReading.readToEnd() ?? Data()
        let (o, e) = try await (stdout, stderr)
        process.waitUntilExit()
        return Result(status: process.terminationStatus, stdout: o, stderr: String(decoding: e, as: UTF8.self))
    }

    func collection(in directory: URL, request: HTTPRequest) async throws -> (URL, UUID) {
        let root = directory.appendingPathComponent("api")
        let store = try await CollectionStore.create(at: root, name: "API")
        let entry = try await store.save(RequestDocument(name: "Request", http: request))
        return (root, entry.id)
    }

    @Test func sendsTheSavedRequestLikeTheAppDoes() async throws {
        let server = try await CaptureServer { _ in .text(#"{"ok":true}"#, status: 201) }
        let request = HTTPRequest(
            method: "POST", url: server.baseURL + "/items",
            query: [KeyValue(name: "q", value: "a b"), KeyValue(name: "q", value: "c")],
            headers: [KeyValue(name: "Accept", value: "application/json"), KeyValue(name: "X-Tag", value: "1")],
            body: .text(#"{"name":"x"}"#, contentType: "application/json")
        )
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: request)
            let result = try await tavo(["send", "--collection", root.path, "--request", id.uuidString])

            #expect(result.status == 0)
            #expect(result.stdout == Data(#"{"ok":true}"#.utf8))
            #expect(result.stderr.contains("201"))

            // Parity: the in-process executor sends the same thing for the same saved request.
            let saved = try #require(await CollectionStore.open(at: root).snapshot.request(id))
            _ = await HTTPExecutor().execute(saved.document.http)
            let fromCLI = server.requests[0], fromLibrary = server.requests[1]
            #expect(fromCLI.method == fromLibrary.method)
            #expect(fromCLI.target == fromLibrary.target)
            #expect(fromCLI.body == fromLibrary.body)
            #expect(Set(fromCLI.headers) == Set(fromLibrary.headers))
        }
    }

    @Test func errorStatusStillSucceeds() async throws {
        let server = try await CaptureServer { _ in .text("boom", status: 500) }
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(url: server.baseURL + "/"))
            let result = try await tavo(["send", "--collection", root.path, "--request", id.uuidString])
            #expect(result.status == 0)
            #expect(result.stdout == Data("boom".utf8))
        }
    }

    @Test func transportFailureExitsWithOne() async throws {
        let port = try await unusedLoopbackPort()
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(url: "http://127.0.0.1:\(port)/"))
            let result = try await tavo(["send", "--collection", root.path, "--request", id.uuidString])
            #expect(result.status == 1)
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("Connection failed"))
        }
    }

    @Test func truncatedBodyExitsWithOne() async throws {
        let server = try await CaptureServer { _ in Reply(body: Data(repeating: 0x61, count: (32 << 20) + 1)) }
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(url: server.baseURL + "/huge"))
            let result = try await tavo(["send", "--collection", root.path, "--request", id.uuidString])
            #expect(result.status == 1)
            #expect(result.stdout.count == 32 << 20)
            #expect(result.stderr.contains("only the beginning"))
        }
    }

    @Test func unknownRequestExitsWithTwo() async throws {
        try await withTemporaryDirectory { directory in
            let (root, _) = try await collection(in: directory, request: HTTPRequest(url: "http://127.0.0.1/"))
            let missing = try await tavo(["send", "--collection", root.path, "--request", UUID().uuidString])
            #expect(missing.status == 2)
            let malformed = try await tavo(["send", "--collection", root.path, "--request", "not-an-id"])
            #expect(malformed.status == 2)
        }
    }

    @Test func unreadableCollectionExitsWithThree() async throws {
        try await withTemporaryDirectory { directory in
            let result = try await tavo(["send", "--collection", directory.path, "--request", UUID().uuidString])
            #expect(result.status == 3)
            #expect(result.stderr.contains("not a Tavo collection"))
        }
    }

    // MARK: Variables

    /// The CLI resolves with the same inputs as the app: environment, collection variables, this Mac's
    /// globals and overrides, and `--var` above them all.
    @Test func variablesResolveLikeTheAppDoes() async throws {
        let server = try await CaptureServer()
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            var manifest = await store.snapshot.manifest
            let shared = VariableBinding(name: "region", value: .literal("eu"))
            manifest.variables = [VariableBinding(name: "base", value: .literal("http://unused.invalid")), shared]
            try await store.saveManifest(manifest)
            let environment = try await store.saveEnvironment(EnvironmentDocument(name: "Local", variables: [
                VariableBinding(name: "base", value: .literal(server.baseURL)),
            ]))
            let request = try await store.save(RequestDocument(name: "R", http: HTTPRequest(
                url: "{{base}}/{{region}}/{{version}}", headers: [KeyValue(name: "X-User", value: "{{user}}")]
            )))

            let support = directory.appendingPathComponent("support")
            let local = LocalState(
                collections: [LocalCollection(manifestID: manifest.id, bookmark: Data(), path: root.path, overrides: [shared.id.uuidString: "us"])],
                globals: [VariableBinding(name: "user", value: .literal("ada")), VariableBinding(name: "version", value: .literal("v1"))]
            )
            try LocalStorage.write(local, named: LocalStorage.stateFileName, in: support)

            let result = try await tavo(["send", "--collection", root.path, "--request", request.id.uuidString,
                                         "--env", "Local", "--var", "version=v2"], support: support)
            #expect(result.status == 0, "\(result.stderr)")

            let context = VariableContext.assemble(
                collection: await store.snapshot, environmentID: environment.id, overrides: local.collections[0].overrideValues,
                globals: local.globals, temporary: [VariableDefinition(name: "version", value: .text("v2"), source: .temporary)]
            )
            _ = await HTTPExecutor().execute(context.resolve(request.document.http) { _ in .missing }.request)
            let fromCLI = server.requests[0], fromApp = server.requests[1]
            #expect(fromCLI.target == "/us/v2")
            #expect(fromCLI.values("X-User") == ["ada"])
            #expect(fromCLI.target == fromApp.target)
            #expect(Set(fromCLI.headers) == Set(fromApp.headers))
        }
    }

    @Test func anUnresolvedVariableExitsWithTwoAndSendsNothing() async throws {
        let server = try await CaptureServer()
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(url: server.baseURL + "/{{missing_thing}}"))
            let result = try await tavo(["send", "--collection", root.path, "--request", id.uuidString])
            #expect(result.status == 2)
            #expect(result.stderr.contains("missing_thing"))
            #expect(server.requests.isEmpty)
        }
    }

    @Test func environmentSelectionErrorsExitWithTwo() async throws {
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(url: "http://127.0.0.1/"))
            let store = try await CollectionStore.open(at: root)
            try await store.saveEnvironment(EnvironmentDocument(name: "Twin"))
            try await store.saveEnvironment(EnvironmentDocument(name: "Twin"))
            let unknown = try await tavo(["send", "--collection", root.path, "--request", id.uuidString, "--env", "Nope"])
            #expect(unknown.status == 2)
            #expect(unknown.stderr.contains("Twin"))
            let ambiguous = try await tavo(["send", "--collection", root.path, "--request", id.uuidString, "--env", "Twin"])
            #expect(ambiguous.status == 2)
            #expect(ambiguous.stderr.contains("id instead"))
        }
    }

    @Test func secretsFromTheEnvironmentAreSentButNeverPrinted() async throws {
        let secret = "cli-s3cr3t-\(UUID().uuidString)"
        let server = try await CaptureServer()
        try await withTemporaryDirectory { directory in
            let (root, id) = try await collection(in: directory, request: HTTPRequest(
                url: server.baseURL + "/", headers: [KeyValue(name: "Authorization", value: "Bearer {{token}}")]
            ))
            let sent = try await tavo(["send", "--collection", root.path, "--request", id.uuidString, "--secret-from-env", "token=TAVO_TEST_TOKEN"],
                                      environment: ["TAVO_TEST_TOKEN": secret])
            #expect(sent.status == 0)
            #expect(server.requests.first?.values("Authorization") == ["Bearer \(secret)"])
            #expect(!sent.stderr.contains(secret))

            // A warning that quotes the header value it sent (repeated lines are joined) shows it masked.
            let other = directory.appendingPathComponent("b")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let (repeatedRoot, repeatedID) = try await collection(in: other, request: HTTPRequest(url: server.baseURL + "/", headers: [
                KeyValue(name: "X-Trace", value: "{{token}}"), KeyValue(name: "X-Trace", value: "second"),
            ]))
            let warned = try await tavo(["send", "--collection", repeatedRoot.path, "--request", repeatedID.uuidString, "--secret-from-env", "token=TAVO_TEST_TOKEN"],
                                        environment: ["TAVO_TEST_TOKEN": secret])
            #expect(warned.status == 0)
            #expect(server.requests.last?.values("X-Trace") == ["\(secret), second"])
            #expect(warned.stderr.contains("X-Trace"))
            #expect(!warned.stderr.contains(secret))

            let unset = try await tavo(["send", "--collection", root.path, "--request", id.uuidString, "--secret-from-env", "token=TAVO_TEST_UNSET_\(UUID().uuidString.prefix(8))"])
            #expect(unset.status == 2)
        }
    }
}
