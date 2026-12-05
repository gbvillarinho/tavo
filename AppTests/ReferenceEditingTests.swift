import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Editing a `{{name}}` from its popover, beside the request: the new value goes where the value that is
/// sent comes from, and the next send uses it.
@MainActor
struct ReferenceEditingTests {
    @Test func theValueIsWrittenToTheSelectedEnvironmentThatSuppliesIt() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        #expect(await model.saveBindings([VariableBinding(name: "stage", value: .literal("shared"))], scope: .collection, in: collection))
        let qa = try #require(await model.createEnvironment(named: "QA", in: collection, variables: [VariableBinding(name: "stage", value: .literal("qa"))]))
        let prod = try #require(await model.createEnvironment(named: "Prod", in: collection, variables: [VariableBinding(name: "stage", value: .literal("prod"))]))
        model.selectEnvironment(qa.id, in: collection)
        let item = try await addRequest("Health", url: server.baseURL + "/{{stage}}", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        let source = try #require(model.editableSource(of: "stage", for: editor))
        #expect(source.value == "qa")
        #expect(await model.setValue("qa-2", of: source, in: collection))

        #expect(model.bindings(.environment(qa.id), in: collection).map(\.literal) == ["qa-2"])
        // The value it shadows and the other environment are untouched.
        #expect(model.bindings(.collection, in: collection).map(\.literal) == ["shared"])
        #expect(model.bindings(.environment(prod.id), in: collection).map(\.literal) == ["prod"])
        await model.send(editor)?.value
        #expect(server.requests.map(\.target) == ["/qa-2"])
    }

    @Test func thisMacsValueIsEditedInsteadOfTheSharedOne() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let host = VariableBinding(name: "host", value: .literal("api.example.com"))
        #expect(await model.saveBindings([host], scope: .collection, in: collection))
        model.setOverride("localhost:8080", for: host, in: collection)
        let item = try await addRequest("Health", url: "http://{{host}}/health", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        let source = try #require(model.editableSource(of: "host", for: editor))
        #expect(source.isLocalOverride)
        #expect(source.value == "localhost:8080")
        #expect(await model.setValue("localhost:9090", of: source, in: collection))

        #expect(collection.overrides[host.id.uuidString] == "localhost:9090")
        #expect(model.bindings(.collection, in: collection).map(\.literal) == ["api.example.com"])
    }

    @Test func secretsAndUndefinedNamesAreNotEditedInPlace() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        #expect(await model.saveBindings([VariableBinding(name: "token", value: .secret)], scope: .collection, in: collection))
        let item = try await addRequest("Me", url: "http://localhost/{{token}}/{{missing}}", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        #expect(model.editableSource(of: "token", for: editor) == nil)
        #expect(model.editableSource(of: "missing", for: editor) == nil)
    }
}
