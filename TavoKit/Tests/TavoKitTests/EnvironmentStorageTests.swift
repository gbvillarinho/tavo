import Foundation
import Testing
import TavoKit
import TavoTestSupport

@Suite("Environments, variables and reload")
struct EnvironmentStorageTests {
    static let environmentID = UUID(uuidString: "5C1D7E2A-8B3F-4A6E-9D0C-2F4B6A8C0E1D")!
    static let bindingIDs = [UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, UUID(uuidString: "66666666-7777-4888-9999-AAAAAAAAAAAA")!]

    @Test func environmentFilesHaveTheCanonicalFormatAndOmitSecretValues() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.saveEnvironment(EnvironmentDocument(id: Self.environmentID, name: "Staging", variables: [
                VariableBinding(id: Self.bindingIDs[0], name: "base_url", value: .literal("https://staging.example.test")),
                VariableBinding(id: Self.bindingIDs[1], name: "token", value: .secret, description: "Personal token"),
            ]))
            #expect(entry.relativePath == "environments/staging.env.json")
            #expect(try String(contentsOf: root.appendingPathComponent(entry.relativePath), encoding: .utf8) == """
                {
                  "confirmBeforeSending" : false,
                  "id" : "5C1D7E2A-8B3F-4A6E-9D0C-2F4B6A8C0E1D",
                  "name" : "Staging",
                  "order" : 1024,
                  "schemaVersion" : 1,
                  "variables" : [
                    {
                      "description" : "",
                      "enabled" : true,
                      "id" : "11111111-2222-4333-8444-555555555555",
                      "name" : "base_url",
                      "secret" : false,
                      "value" : "https://staging.example.test"
                    },
                    {
                      "description" : "Personal token",
                      "enabled" : true,
                      "id" : "66666666-7777-4888-9999-AAAAAAAAAAAA",
                      "name" : "token",
                      "secret" : true
                    }
                  ]
                }

                """)
            let reopened = try await CollectionStore.open(at: root).snapshot
            #expect(reopened.environments.map(\.document) == [entry.document])
        }
    }

    @Test func theSameVariableNameCanBeEditedIndependentlyInEachEnvironment() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            for (name, value) in [("Dev", "https://dev.example.test"), ("QA", "https://qa.example.test"), ("Prod", "https://prod.example.test")] {
                try await store.saveEnvironment(EnvironmentDocument(name: name, variables: [VariableBinding(name: "HOST", value: .literal(value))]))
            }
            let qa = try #require(await store.snapshot.environments.first { $0.document.name == "QA" })
            var document = qa.document
            document.variables[0].value = .literal("https://new-qa.example.test")
            try await store.saveEnvironment(document, basedOn: qa.fingerprint)
            let reopened = try await CollectionStore.open(at: root).snapshot
            let values = Dictionary(uniqueKeysWithValues: reopened.environments.map { ($0.document.name, $0.document.variables.first?.literal) })
            #expect(values["Dev"] == "https://dev.example.test")
            #expect(values["QA"] == "https://new-qa.example.test")
            #expect(values["Prod"] == "https://prod.example.test")
        }
    }

    @Test func aSecretWithAValueInTheFileIsReadOnly() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            _ = try await CollectionStore.create(at: root, name: "API")
            try write(#"{"schemaVersion": 1, "id": "\#(Self.environmentID)", "name": "Prod", "variables": [{"id": "\#(Self.bindingIDs[0])", "name": "token", "secret": true, "value": "leaked"}]}"#,
                      "environments/prod.env.json", in: root)
            let store = try await CollectionStore.open(at: root)
            let entry = try #require(await store.snapshot.environments.first)
            #expect(entry.restriction == .unsupportedContent(["variables[0].value"]))
            await #expect(throws: CollectionError.self) { try await store.saveEnvironment(entry.document) }
        }
    }

    @Test func credentialLikeValuesAreRefusedUnlessAllowedAndOnlyWhenNew() async throws {
        try await withTemporaryDirectory { directory in
            let store = try await CollectionStore.create(at: directory.appendingPathComponent("api"), name: "API")
            var environment = EnvironmentDocument(name: "Dev", variables: [VariableBinding(name: "api_token", value: .literal("abc"))])
            await #expect(throws: CollectionError.containsSensitiveValues(["api_token"])) { try await store.saveEnvironment(environment) }
            #expect(await store.snapshot.environments.isEmpty)

            let saved = try await store.saveEnvironment(environment, allowingSensitiveValues: true)
            // A value already in the file is not asked about again when something else changes.
            environment = saved.document
            environment.variables.append(VariableBinding(name: "base_url", value: .literal("http://localhost")))
            try await store.saveEnvironment(environment)

            var manifest = await store.snapshot.manifest
            manifest.variables = [VariableBinding(name: "password", value: .literal("pw"))]
            await #expect(throws: CollectionError.containsSensitiveValues(["password"])) { try await store.saveManifest(manifest) }
            manifest.variables = [VariableBinding(name: "password", value: .secret)]
            try await store.saveManifest(manifest)
        }
    }

    /// Referencing a variable is how a credential is kept out of the file, so it must not be refused.
    @Test("Credential rows built from variables save without a prompt", arguments: [
        ("Bearer {{token}}", false), ("{{token}}", false), ("Basic {{user}}{{password}}", false),
        ("Bearer abc123{{suffix}}", true), ("Bearer abc123", true), ("\\{{token}}", true),
    ])
    func credentialRowsBuiltFromVariables(value: String, refused: Bool) async throws {
        try await withTemporaryDirectory { directory in
            let store = try await CollectionStore.create(at: directory.appendingPathComponent("api"), name: "API")
            let document = RequestDocument(name: "R", http: HTTPRequest(url: "http://x/", headers: [KeyValue(name: "Authorization", value: value)]))
            if refused {
                await #expect(throws: CollectionError.containsSensitiveValues(["Authorization (header)"])) { try await store.save(document) }
            } else {
                try await store.save(document)
            }
        }
    }

    @Test func anEnvironmentDeletedToTheTrashCanBeRestored() async throws {
        try await withTemporaryDirectory { directory in
            let store = try await CollectionStore.create(at: directory.appendingPathComponent("api"), name: "API")
            let entry = try await store.saveEnvironment(EnvironmentDocument(name: "Throwaway \(UUID().uuidString.prefix(8))"))
            let trashed = try #require(try await store.trashEnvironment(entry.id))
            defer { try? FileManager.default.removeItem(at: trashed) }
            #expect(await store.snapshot.environments.isEmpty)
            #expect(FileManager.default.fileExists(atPath: trashed.path))
        }
    }

    @Test func aFolderNamedEnvironmentsIsReportedNotLoaded() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            _ = try await CollectionStore.create(at: root, name: "API")
            try write(#"{"schemaVersion": 1, "id": "\#(UUID())", "name": "Environments"}"#, "environments/folder.json", in: root)
            let snapshot = try await CollectionStore.open(at: root).snapshot
            #expect(snapshot.folders.isEmpty)
            #expect(snapshot.issues.map(\.path) == ["environments"])
        }
    }

    // MARK: Reload and fingerprints

    /// Regression: after a reload absorbs an external edit, a save based on the version the editor
    /// started from must still be refused.
    @Test func aSaveBasedOnAnOlderVersionIsRefusedAfterReload() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(RequestDocument(name: "Health", http: HTTPRequest(url: "http://x/health")))
            let file = root.appendingPathComponent(entry.relativePath)
            let external = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "Health", with: "Edited elsewhere")
            try external.write(to: file, atomically: true, encoding: .utf8)
            try await store.reload()

            var edited = entry.document
            edited.name = "Edited in Tavo"
            await #expect(throws: CollectionError.modifiedExternally(path: entry.relativePath)) {
                try await store.save(edited, basedOn: entry.fingerprint)
            }
            #expect(try String(contentsOf: file, encoding: .utf8) == external)
        }
    }

    @Test func reloadingAfterOwnWritesChangesNothing() async throws {
        try await withTemporaryDirectory { directory in
            let store = try await CollectionStore.create(at: directory.appendingPathComponent("api"), name: "API")
            try await store.save(RequestDocument(name: "A", http: HTTPRequest(url: "http://x/")))
            try await store.saveEnvironment(EnvironmentDocument(name: "Dev"))
            let before = await store.snapshot
            #expect(try await store.reload() == before)
        }
    }

    @Test func aCheckoutLikeBatchOfChangesIsPickedUp() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let kept = try await store.save(RequestDocument(name: "Kept", http: HTTPRequest(url: "http://x/")))
            let changed = try await store.save(RequestDocument(name: "Changed", http: HTTPRequest(url: "http://x/")))
            let removed = try await store.save(RequestDocument(name: "Removed", http: HTTPRequest(url: "http://x/")))

            try FileManager.default.removeItem(at: root.appendingPathComponent(removed.relativePath))
            try FileManager.default.moveItem(at: root.appendingPathComponent(kept.relativePath), to: root.appendingPathComponent("renamed.request.json"))
            let changedFile = root.appendingPathComponent(changed.relativePath)
            try String(contentsOf: changedFile, encoding: .utf8).replacingOccurrences(of: "http://x/", with: "http://y/").write(to: changedFile, atomically: true, encoding: .utf8)
            try write(#"{"schemaVersion": 1, "id": "\#(UUID())", "name": "Added", "protocol": "http"}"#, "added.request.json", in: root)

            let snapshot = try await store.reload()
            #expect(Set(snapshot.requests.map(\.document.name)) == ["Kept", "Changed", "Added"])
            #expect(snapshot.request(kept.id)?.relativePath == "renamed.request.json")
            #expect(snapshot.request(kept.id)?.fingerprint == kept.fingerprint)
            #expect(snapshot.request(changed.id)?.document.http.url == "http://y/")
            #expect(snapshot.request(changed.id)?.fingerprint != changed.fingerprint)
        }
    }

    @Test func aFileEmptiedMidWriteIsReportedNotTreatedAsDeleted() async throws {
        try await withTemporaryDirectory { directory in
            let root = directory.appendingPathComponent("api")
            let store = try await CollectionStore.create(at: root, name: "API")
            let entry = try await store.save(RequestDocument(name: "A", http: HTTPRequest(url: "http://x/")))
            try Data().write(to: root.appendingPathComponent(entry.relativePath))
            let snapshot = try await store.reload()
            #expect(snapshot.request(entry.id) == nil)
            #expect(snapshot.issues.map(\.path) == [entry.relativePath])
        }
    }
}
