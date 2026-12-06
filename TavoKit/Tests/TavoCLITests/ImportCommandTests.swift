import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Runs the built `tavo import` as a subprocess.
@Suite("tavo import")
struct ImportCommandTests {
    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    func tavo(_ arguments: [String], stdin: String? = nil, support: URL) async throws -> Result {
        let process = Process()
        process.executableURL = TestResources.productsDirectory.appendingPathComponent("tavo")
        process.arguments = ["import"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["TAVO_SUPPORT_DIRECTORY": support.path]) { $1 }
        let out = Pipe(), err = Pipe(), input = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(Data((stdin ?? "").utf8))
        try input.fileHandleForWriting.close()
        async let stdout = out.fileHandleForReading.readToEnd() ?? Data()
        async let stderr = err.fileHandleForReading.readToEnd() ?? Data()
        let (o, e) = try await (stdout, stderr)
        process.waitUntilExit()
        return Result(status: process.terminationStatus, stdout: String(decoding: o, as: UTF8.self), stderr: String(decoding: e, as: UTF8.self))
    }

    @Test func createsACollectionAndNeverOverwrites() async throws {
        try await withTemporaryDirectory { directory in
            let output = directory.appendingPathComponent("Shop")
            let fixture = TestResources.url("import/bruno-bru").path
            let refused = try await tavo([fixture, "--output", output.path], support: directory)
            #expect(refused.status == 2, "lossy parts need --allow-lossy")
            #expect(!FileManager.default.fileExists(atPath: output.path))

            let result = try await tavo([fixture, "--output", output.path, "--allow-lossy"], support: directory)
            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stderr.contains("Imported to"))
            #expect(result.stderr.contains("not saved: the command line can't write to the Keychain"))
            #expect(!result.stderr.contains("fixture-password-not-real"))
            let snapshot = try CollectionStore.readSnapshot(at: output).snapshot
            #expect(snapshot.requests.count == 6)
            #expect(snapshot.environments.count == 2)

            let again = try await tavo([fixture, "--output", output.path, "--allow-lossy"], support: directory)
            #expect(again.status == 1)
        }
    }

    @Test func checkReportsJSONAndWritesNothing() async throws {
        try await withTemporaryDirectory { directory in
            let result = try await tavo([TestResources.url("import/petstore-openapi-3.0.yaml").path, "--check", "--report", "json"], support: directory)
            #expect(result.status == 0, "\(result.stderr)")
            let report = try #require(try JSONSerialization.jsonObject(with: Data(result.stdout.utf8)) as? [String: Any])
            #expect(report["format"] as? String == "openAPI")
            #expect((report["summary"] as? [String: Int])?["requests"] == 4)
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        }
    }

    @Test func readsStandardInputAndAddsToAnExistingCollection() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let result = try await tavo(["-", "--into", fixture.root.path], stdin: "curl -X POST https://api.example.test/ping -d 'a=1'", support: directory)
            #expect(result.status == 0, "\(result.stderr)")
            let snapshot = try CollectionStore.readSnapshot(at: fixture.root).snapshot
            #expect(snapshot.requests.contains { $0.document.name == "POST api.example.test/ping" })
        }
    }

    @Test func malformedAndUnsupportedInputExitWithDistinctCodes() async throws {
        try await withTemporaryDirectory { directory in
            let malformed = try await tavo(["-", "--check"], stdin: #"{"openapi": "3.0.0", "paths": {"#, support: directory)
            #expect(malformed.status == 3, "\(malformed.stderr)")
            let substitution = try await tavo(["-", "--check"], stdin: "curl https://a.test/$(id)", support: directory)
            #expect(substitution.status == 2, "\(substitution.stderr)")
            let missing = try await tavo([directory.appendingPathComponent("missing.json").path, "--check"], support: directory)
            #expect(missing.status == 3, "\(missing.stderr)")
        }
    }
}
