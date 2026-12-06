import Foundation
import Testing
import TavoKit
import TavoTestSupport

/// Runs the built `tavo export` as a subprocess, the way a CI job would.
@Suite("tavo export")
struct ExportCommandTests {
    struct Result {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    func tavo(_ arguments: [String], support: URL? = nil) async throws -> Result {
        let process = Process()
        process.executableURL = TestResources.productsDirectory.appendingPathComponent("tavo")
        process.arguments = ["export"] + arguments
        let isolated = support ?? FileManager.default.temporaryDirectory.appendingPathComponent("TavoTests-absent-\(UUID().uuidString)")
        process.environment = ProcessInfo.processInfo.environment.merging(["TAVO_SUPPORT_DIRECTORY": isolated.path]) { $1 }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        async let stdout = out.fileHandleForReading.readToEnd() ?? Data()
        async let stderr = err.fileHandleForReading.readToEnd() ?? Data()
        let (o, e) = try await (stdout, stderr)
        process.waitUntilExit()
        return Result(status: process.terminationStatus, stdout: String(decoding: o, as: UTF8.self), stderr: String(decoding: e, as: UTF8.self))
    }

    func report(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func exportsTheCollectionAndReportsWhatItWrote() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let output = directory.appendingPathComponent("copy")
            let result = try await tavo(["--collection", fixture.root.path, "--output", output.path])
            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.isEmpty)
            #expect(result.stderr.contains("Exported to"))
            #expect(try CollectionStore.readSnapshot(at: output).snapshot.requests.count == 5)

            // A second run never overwrites the folder.
            let again = try await tavo(["--collection", fixture.root.path, "--output", output.path])
            #expect(again.status == 1)
            let replace = try await tavo(["--collection", fixture.root.path, "--output", output.path, "--replace"])
            #expect(replace.status == 1, "--replace never replaces a folder")
        }
    }

    @Test func lossyAndCredentialFindingsAreRefusedUntilAccepted() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let canary = "canary-cli-9XY"
            try fixture.put(RequestDocument(id: fixture.health, name: "Health", order: 1024, http: HTTPRequest(
                url: "https://api.example.test/health", headers: [KeyValue(name: "X-Api-Key", value: canary, enabled: false)])), "health.request.json")
            let output = directory.appendingPathComponent("shop.json")
            let base = ["--collection", fixture.root.path, "--format", "postman", "--include-env", "none", "--output", output.path]

            let refused = try await tavo(base + ["--report", "json"])
            #expect(refused.status == 2)
            let findings = try #require(try report(refused.stdout)["findings"] as? [[String: Any]])
            #expect(findings.contains { $0["code"] as? String == "credential-detected" || $0["code"] as? String == "credential-suspected" })
            #expect(findings.contains { $0["severity"] as? String == "lossy" && $0["blocking"] as? Bool == true })
            #expect(refused.stderr.contains("--redact") && refused.stderr.contains("--allow-lossy"))
            #expect(!FileManager.default.fileExists(atPath: output.path))

            let onlyLossy = try await tavo(base + ["--allow-lossy"])
            #expect(onlyLossy.status == 2, "accepting differences does not accept credentials")

            let accepted = try await tavo(base + ["--allow-lossy", "--redact", "--report", "json"])
            #expect(accepted.status == 0, "\(accepted.stderr)")
            #expect((try report(accepted.stdout)["published"] as? String)?.hasSuffix("/shop.json") == true)
            for text in [refused.stdout, refused.stderr, accepted.stdout, accepted.stderr, try String(contentsOf: output, encoding: .utf8)] {
                #expect(!text.contains(canary))
            }
        }
    }

    @Test func checkWritesNothing() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let result = try await tavo(["--collection", fixture.root.path, "--folder", fixture.admin.uuidString, "--check"])
            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stderr.contains("1 request, 1 folder, 0 environments"))
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Shop"])
        }
    }

    @Test func curlGoesToStandardOutputAndTheReportElsewhere() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let result = try await tavo(["--collection", fixture.root.path, "--request", fixture.getUser.uuidString, "--format", "curl", "--report", "json"])
            #expect(result.status == 0, "\(result.stderr)")
            #expect(result.stdout.hasPrefix("curl -q "))
            #expect(result.stdout.contains("--url '{{base}}/users/{{user-id}}?fields=id,name&tag=a&tag='"))
            #expect(try report(result.stderr)["format"] as? String == "curl")

            let shared = try await tavo(["--collection", fixture.root.path, "--request", fixture.getUser.uuidString, "--format", "curl",
                                         "--resolve-shared", "--env", "Dev"])
            #expect(shared.status == 0, "\(shared.stderr)")
            #expect(shared.stdout.contains("http://localhost:8080/users/42"))
            #expect(shared.stdout.contains("Bearer {{token}}"))
        }
    }

    @Test(arguments: [
        ["--format", "curl", "--output", "x"],
        ["--format", "curl"],
        ["--folder", "not-a-uuid", "--check"],
        ["--check", "--env", "Nope"],
        ["--check", "--resolve-shared"],
        ["--output"],
    ])
    func usageErrorsExitWithTwo(arguments: [String]) async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let result = try await tavo(["--collection", fixture.root.path] + arguments)
            #expect(result.status == 2, "\(arguments): \(result.stderr)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == ["Shop"])
        }
    }

    @Test func unreadableOrInconsistentCollectionsExitWithThree() async throws {
        try await withTemporaryDirectory { directory in
            let missing = try await tavo(["--collection", directory.appendingPathComponent("nothing").path, "--check"])
            #expect(missing.status == 3)

            let fixture = try ExportFixture.make(in: directory)
            try fixture.writeRaw("{ broken", "users/broken.request.json")
            let broken = try await tavo(["--collection", fixture.root.path, "--check"])
            #expect(broken.status == 3, "\(broken.stderr)")
            #expect(broken.stderr.contains("users/broken.request.json"))
        }
    }
}
