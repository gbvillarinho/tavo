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

    func tavo(_ arguments: [String]) async throws -> Result {
        let process = Process()
        process.executableURL = TestResources.productsDirectory.appendingPathComponent("tavo")
        process.arguments = arguments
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
}
