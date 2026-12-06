import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Export from the app reads the saved files: unsaved edits are counted and left out, and environments
/// exported from the manager come from disk after pending writes.
@MainActor
struct ExportWorkflowTests {
    @Test func unsavedEditsAreCountedAndLeftOutOfTheExport() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let folder = try #require(await model.createFolder(named: "Users", in: nil, of: collection))
        let inside = try await addRequest("Inside", url: "http://localhost/inside", to: collection, in: model)
        let outside = try await addRequest("Outside", url: "http://localhost/outside", to: collection, in: model)
        guard case .request(_, let insideID) = inside else { return }
        await model.move(insideID, to: folder, at: 0, in: collection)

        let edited = try #require(model.editor(for: inside))
        edited.draft.http.url = "http://localhost/unsaved-edit"
        _ = try #require(model.editor(for: outside))

        #expect(model.editedRequestCount(in: .collection, of: collection) == 1)
        #expect(model.editedRequestCount(in: .folder(folder), of: collection) == 1)
        #expect(model.editedRequestCount(in: .request(insideID), of: collection) == 1)
        guard case .request(_, let outsideID) = outside else { return }
        #expect(model.editedRequestCount(in: .request(outsideID), of: collection) == 0)

        let plan = try await model.planExport(collection, scope: .folder(folder), environments: nil, format: .tavo, redact: false, curl: .template)
        let destination = sandbox.directory.appending(path: "Export")
        let published = try await model.publishExport(plan, to: destination, allowLossy: false, replacing: nil)
        let exported = try allText(under: published)
        #expect(exported.contains("http://localhost/inside"))
        #expect(!exported.contains("unsaved-edit"))
        #expect(!exported.contains("outside"))
    }

    @Test func secretValuesFromTheKeychainAreNeverExported() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let token = VariableBinding(name: "token", value: .secret)
        let environment = try #require(await model.createEnvironment(named: "Dev", in: collection, variables: [token]))
        let canary = "canary-keychain-4QQ"
        model.setSecretValue(canary, for: token, scope: .environment(environment.id), in: collection)
        #expect(sandbox.secrets.values.values.contains(canary), "the secret is in the Keychain")

        for format in [ExportFormat.tavo, .postman, .bruno, .insomnia] {
            let plan = try await model.planExport(collection, scope: .environments([environment.id]), environments: nil, format: format,
                                                  redact: false, curl: .template)
            let text = plan.artifact.files.map { String(decoding: $0.data, as: UTF8.self) }.joined()
            #expect(text.contains("token"), "\(format)")
            #expect(!text.contains(canary), "\(format)")
        }
    }
}
