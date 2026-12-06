import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Import from the app: recognized credentials go to the Keychain under the destination collection and
/// never into its files; a failure leaves the collection and the Keychain as they were; a pasted curl
/// command fills the editor without saving or sending.
@MainActor
struct ImportWorkflowTests {
    static let token = "fixture-import-token-7Hq2"
    static let postman = """
    {"info": {"name": "Imported", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
     "item": [{"name": "A", "request": {"method": "GET", "header": [{"key": "Authorization", "value": "Bearer \(token)"}], "url": "https://a.example.test/a"}},
              {"name": "B", "request": {"method": "GET", "url": "https://a.example.test/b"}}]}
    """

    @Test func aNewCollectionGetsItsCredentialsInTheKeychainOnly() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let plan = try await model.planImport(.text(Self.postman, name: "Clipboard"), credentials: .secrets, takenVariableNames: [])
        let collection = try await model.importAsNewCollection(plan, named: "Imported", in: sandbox.directory, createsParent: false)
        collection.stopWatching()

        #expect(collection.snapshot?.requests.count == 2)
        #expect(!(try allText(under: URL(filePath: collection.path))).contains(Self.token))
        let secret = try #require(collection.snapshot?.manifest.variables.first { $0.isSecret })
        #expect(sandbox.secrets.values[SecretStore.account(collection: collection.id, binding: secret.id)] == Self.token)
    }

    @Test func aFailedKeychainWriteImportsNothingIntoAnOpenCollection() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let before = try allText(under: URL(filePath: collection.path))
        let plan = try await model.planImport(.text(Self.postman, name: "Clipboard"), credentials: .secrets, takenVariableNames: [])
        let prepared = plan.prepare(into: try #require(collection.snapshot), parent: nil, variables: .keepExisting)

        sandbox.secrets.fail { $0.write = true }
        await #expect(throws: ImportError.self) { try await model.importIntoCollection(prepared, collection: collection) }
        #expect(try allText(under: URL(filePath: collection.path)) == before)
        #expect(sandbox.secrets.values.isEmpty)
        #expect(collection.snapshot?.requests.isEmpty == true)
    }

    @Test func aFailedWriteRemovesTheNewKeychainItems() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let plan = try await model.planImport(.text(Self.postman, name: "Clipboard"), credentials: .secrets, takenVariableNames: [])
        let prepared = plan.prepare(into: try #require(collection.snapshot), parent: nil, variables: .keepExisting)
        // Changed outside Tavo after the preview: saving the merged variables must be refused.
        let manifest = URL(filePath: collection.path).appending(path: "collection.json")
        let external = try String(contentsOf: manifest, encoding: .utf8).replacingOccurrences(of: #""name" : "API""#, with: #""name" : "API (edited)""#)
        try external.write(to: manifest, atomically: true, encoding: .utf8)

        await #expect(throws: (any Error).self) { try await model.importIntoCollection(prepared, collection: collection) }
        #expect(try String(contentsOf: manifest, encoding: .utf8) == external)
        #expect(sandbox.secrets.values.isEmpty)
        #expect(try sandbox.requestFiles(in: collection).isEmpty)
    }

    @Test func pastingACurlCommandFillsTheEditorWithoutSavingOrSending() throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let editor = scratchEditor(url: "https://old.example.test")
        let undo = try #require(model.pasteCurlCommand("curl -X PUT 'https://new.example.test/x?a=1' -H 'Accept: text/plain' --data-raw 'hi'", into: editor))
        #expect(editor.draft.http.method == "PUT")
        #expect(editor.draft.http.url == "https://new.example.test/x")
        #expect(editor.draft.http.query == [KeyValue(name: "a", value: "1")])
        #expect(editor.draft.http.headers == [KeyValue(name: "Accept", value: "text/plain")])
        #expect(editor.draft.http.body == .text("hi", contentType: "application/x-www-form-urlencoded"))
        #expect(editor.phase == .idle)
        #expect(editor.saved == nil)
        undo()
        #expect(editor.draft.http == HTTPRequest(url: "https://old.example.test"))
        #expect(model.pasteCurlCommand("https://plain.example.test", into: editor) == nil)
    }
}
