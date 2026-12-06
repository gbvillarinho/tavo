import Foundation
import Testing
@testable import TavoKit
import TavoTestSupport

@Suite("Export privacy")
struct ExportPrivacyTests {
    /// Synthetic credentials; none of them is real.
    static let canaries = [
        "canary-header-7Q9", "canary-query-4KX", "canary-userinfo-8PL", "canary-urlquery-2ZD", "canary-json-5MV",
        "canary-form-3RB", "canary-var-6TT", "canary-env-1HW", "ghp_" + String(repeating: "C", count: 36),
    ]

    /// A collection holding each canary somewhere a credential could hide, including disabled rows.
    func leakyCollection(in directory: URL) throws -> ExportFixture {
        let fixture = try ExportFixture.make(in: directory)
        let c = Self.canaries
        try fixture.put(CollectionManifest(id: fixture.collectionID, name: "Shop", variables: [
            VariableBinding(name: "apiKey", value: .literal(c[6])),
            VariableBinding(name: "base", value: .literal("https://api.example.test")),
        ]), "collection.json")
        try fixture.put(RequestDocument(id: fixture.health, name: "Health", order: 1024, http: HTTPRequest(
            method: "POST",
            url: "https://user:\(c[2])@api.example.test/health?access_token=\(c[3])&page=2",
            query: [KeyValue(name: "api_key", value: c[1], enabled: false)],
            headers: [KeyValue(name: "X-Session", value: "s=\(c[0])"), KeyValue(name: "X-Note", value: c[8])],
            body: .text(#"{"user": {"password": "\#(c[4])"}, "ok": "{{base}}"}"#, contentType: "application/json")
        )), "health.request.json")
        try fixture.put(RequestDocument(id: fixture.zeta, name: "Zeta", order: 512, http: HTTPRequest(
            method: "POST", url: "{{base}}/login", body: .text("user=ada&password=\(c[5])", contentType: "application/x-www-form-urlencoded")
        )), "zeta.request.json")
        try fixture.put(EnvironmentDocument(id: fixture.dev, name: "Dev", order: 1024, variables: [
            VariableBinding(name: "client_secret", value: .literal(c[7])),
            VariableBinding(name: "token", value: .literal("{{apiKey}}")),
        ]), "environments/dev.env.json")
        return fixture
    }

    func everything(_ plan: ExportPlan) -> String {
        plan.artifact.files.map { $0.path + "\n" + String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")
            + plan.findings.map { "\($0.entity.label) \($0.field ?? "") \($0.message) \($0.remedy ?? "")" }.joined(separator: "\n")
            + (plan.artifact.suggestedName)
    }

    @Test(arguments: [ExportFormat.tavo, .postman, .insomnia, .bruno])
    func everySuspectedCredentialIsFoundAndTheRedactedCopyHasNone(format: ExportFormat) async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try leakyCollection(in: directory)
            let source = try ExportSource.capture(collection: fixture.root, scope: .collection)

            let unredacted = try Exporter.plan(source, format: format)
            let security = unredacted.findings.filter { $0.severity == .security }
            #expect(Set(security.compactMap(\.field)).isSuperset(of: [
                "header 1 “X-Session”", "header 2 “X-Note”", "query parameter 1 “api_key”", "URL user information",
                "URL query “access_token”", "body field “password”", "collection variable “apiKey”", "environment variable “client_secret”",
            ]), "\(security.map(\.field))")
            #expect(unredacted.blockers(allowLossy: true).count == security.count, "unredacted export is refused")
            #expect(throws: ExportError.self) { try ExportPublisher.publish(unredacted, to: directory.appendingPathComponent("refused"), allowLossy: true) }
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("refused").path))
            // Findings name where, never what.
            let reports = unredacted.findings.map { "\($0.entity.label) \($0.field ?? "") \($0.message) \($0.remedy ?? "")" }.joined()
            for canary in Self.canaries { #expect(!reports.contains(canary)) }

            let redacted = try Exporter.plan(source, format: format, redact: true)
            #expect(redacted.blockers(allowLossy: true).isEmpty, "\(redacted.blockers(allowLossy: true))")
            let output = try ExportPublisher.publish(redacted, to: directory.appendingPathComponent("out"), allowLossy: true)
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: output.path, isDirectory: &isDirectory)
            let written = isDirectory.boolValue
                ? try ExportFixture.tree(output).map { $0.key + "\n" + String(decoding: $0.value, as: UTF8.self) }.joined(separator: "\n")
                : output.lastPathComponent + "\n" + (try String(contentsOf: output, encoding: .utf8))
            for canary in Self.canaries {
                #expect(!written.contains(canary), "\(canary) in \(format) export")
                #expect(!everything(redacted).contains(canary))
            }
            // A variable reference is kept: it names the credential instead of holding it.
            #expect(written.contains("apiKey"))
        }
    }

    @Test func referencesAndDocumentedSchemesAreNotCredentials() {
        for value in ["{{token}}", "Bearer {{token}}", "Basic {{basic}}", "token {{gh}}", "{{$uuid}}", ""] {
            #expect(ExportPrivacy.isReferenceOnly(value) || value.isEmpty, "\(value)")
        }
        // The save-time check accepts short words around a reference; export does not.
        for value in ["abc{{token}}", "Bearer x{{token}}", "{{user}}:{{password}}", "Bearerish {{token}}", "Bearer  literal"] {
            #expect(!ExportPrivacy.isReferenceOnly(value), "\(value)")
        }
    }

    @Test func aBodyWithoutFindingsIsWrittenByteForByte() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .request(fixture.create)), format: .tavo, redact: true)
            let request = try #require(plan.artifact.files.first { $0.path.hasSuffix("create.request.json") })
            let document = try JSONDecoder().decode(RequestDocument.self, from: request.data)
            #expect(document.http.body == .text(#"{"name": "{{name}}", "literal": "\{{kept}}"}"#, contentType: "application/json"))
        }
    }

    @Test func aNameThatLooksLikeACredentialIsReplacedInTheCopy() async throws {
        try await withTemporaryDirectory { directory in
            let fixture = try ExportFixture.make(in: directory)
            let token = "xoxb-" + String(repeating: "9", count: 20)
            try fixture.put(RequestDocument(id: fixture.zeta, name: "Call \(token)", order: 512, http: HTTPRequest(url: "{{base}}/z")), "zeta.request.json")
            let plan = try Exporter.plan(try ExportSource.capture(collection: fixture.root, scope: .request(fixture.zeta)), format: .postman, redact: true)
            #expect(plan.findings.contains { $0.code == "credential-in-name" })
            #expect(!everything(plan).contains(token))
        }
    }
}
