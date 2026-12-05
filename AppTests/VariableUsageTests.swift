import Foundation
import Testing
import TavoKit
@testable import Tavo

/// The Variables inspector marks the rows the open request reads instead of listing them separately:
/// the definition whose value is sent, definitions that are not sent and why, and references that
/// nothing defines.
@MainActor
struct VariableUsageTests {
    @Test func marksTheSentDefinitionAndExplainsTheOthers() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Library")))
        let prodHost = VariableBinding(name: "HOST", value: .literal("https://api.library.test"))
        let qaHost = VariableBinding(name: "HOST", value: .literal("https://api.qa.library.test"))
        let debug = VariableBinding(name: "DEBUG", value: .literal("true"), enabled: false)
        let collectionHost = VariableBinding(name: "HOST", value: .literal("https://fallback.test"))
        let unused = VariableBinding(name: "UNUSED", value: .literal("x"))
        let prod = try #require(await model.createEnvironment(named: "prod", in: collection, variables: [prodHost]))
        let qa = try #require(await model.createEnvironment(named: "qa", in: collection, variables: [qaHost, debug]))
        #expect(await model.saveBindings([collectionHost, unused], scope: .collection, in: collection))
        model.selectEnvironment(qa.id, in: collection)
        let item = try await addRequest("Books", url: "{{HOST}}/books?debug={{DEBUG}}&token={{TOKEN}}", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        let usage = RequestUsage(editor: editor, model: model)

        let sent = try #require(usage.marker(for: qaHost))
        #expect(sent.inEffect && !sent.isProblem)
        #expect(sent.help.contains("https://api.qa.library.test"))
        let shadowed = try #require(usage.marker(for: collectionHost))
        #expect(!shadowed.inEffect)
        #expect(shadowed.help.contains("Environment “qa”"))
        let otherEnvironment = try #require(usage.marker(for: prodHost))
        #expect(!otherEnvironment.inEffect)
        let disabled = try #require(usage.marker(for: debug))
        #expect(!disabled.inEffect && disabled.isProblem)
        #expect(disabled.help.contains("disabled"))
        #expect(usage.marker(for: unused) == nil)
        #expect(usage.undefined == ["TOKEN"])
        _ = prod
    }

    @Test func aNameOnlyAnUnselectedEnvironmentDefinesIsListedAndMarked() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Library")))
        let prodHost = VariableBinding(name: "HOST", value: .literal("https://api.library.test"))
        _ = try #require(await model.createEnvironment(named: "prod", in: collection, variables: [prodHost]))
        model.selectEnvironment(nil, in: collection)
        let item = try await addRequest("Books", url: "{{HOST}}/books", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        let usage = RequestUsage(editor: editor, model: model)

        // Nothing the request can see defines HOST, so it can be created from the inspector…
        #expect(usage.undefined == ["HOST"])
        // …and the definition in the unselected environment says when it would be used.
        let marker = try #require(usage.marker(for: prodHost))
        #expect(!marker.inEffect)
        #expect(marker.help.contains("when this environment is selected"))
    }

    @Test func switchingTheEnvironmentMovesTheMark() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Library")))
        let prodHost = VariableBinding(name: "HOST", value: .literal("https://api.library.test"))
        let qaHost = VariableBinding(name: "HOST", value: .literal("https://api.qa.library.test"))
        let prod = try #require(await model.createEnvironment(named: "prod", in: collection, variables: [prodHost]))
        let qa = try #require(await model.createEnvironment(named: "qa", in: collection, variables: [qaHost]))
        let item = try await addRequest("Books", url: "{{HOST}}/books", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        model.selectEnvironment(qa.id, in: collection)
        #expect(RequestUsage(editor: editor, model: model).marker(for: qaHost)?.inEffect == true)
        #expect(RequestUsage(editor: editor, model: model).marker(for: prodHost)?.inEffect == false)

        model.selectEnvironment(prod.id, in: collection)
        #expect(RequestUsage(editor: editor, model: model).marker(for: prodHost)?.inEffect == true)
        #expect(RequestUsage(editor: editor, model: model).marker(for: qaHost)?.inEffect == false)
    }
}
