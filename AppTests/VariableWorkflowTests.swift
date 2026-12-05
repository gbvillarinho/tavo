import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Environments, variables and secrets, driven through the model the views use. Keychain values live
/// in the sandbox's in-memory store; requests go to a loopback capture server.
@MainActor
struct VariableWorkflowTests {
    @Test func eachSendKeepsTheEnvironmentItStartedWith() async throws {
        let sandbox = try TestSandbox()
        let server = try await CaptureServer()
        defer { server.stop() }
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let staging = try #require(await model.createEnvironment(named: "Staging", in: collection, variables: [VariableBinding(name: "stage", value: .literal("staging"))]))
        let production = try #require(await model.createEnvironment(named: "Production", in: collection, variables: [VariableBinding(name: "stage", value: .literal("production"))]))
        model.selectEnvironment(staging.id, in: collection)
        let item = try await addRequest("Health", url: server.baseURL + "/{{stage}}", to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        let task = try #require(model.send(editor))
        // Switched (in any window) while the request is on its way.
        model.selectEnvironment(production.id, in: collection)
        await task.value
        #expect(server.requests.map(\.target) == ["/staging"])
        #expect(editor.lastResult?.environment == "Staging")

        await model.send(editor)?.value
        #expect(server.requests.map(\.target) == ["/staging", "/production"])
        #expect(editor.lastResult?.environment == "Production")
    }

    @Test func aDynamicValueIsGeneratedOncePerSendAndShownAsSent() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.setDisplayURL(server.baseURL + "/items/{{$uuid}}")
        editor.draft.http.headers = [KeyValue(name: "X-Request-ID", value: "{{$uuid}}")]

        await model.send(editor)?.value
        let sent = try #require(server.requests.first)
        let id = try #require(sent.values("X-Request-ID").first)
        #expect(UUID(uuidString: id) != nil)
        #expect(sent.target == "/items/\(id)")
        let result = try #require(editor.lastResult)
        #expect(result.resolution.display.url == server.baseURL + "/items/\(id)")

        await model.send(editor)?.value
        #expect(server.requests.last?.values("X-Request-ID") != [id])
    }

    @Test func anUnresolvedVariableBlocksSendAndSaysWhich() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.setDisplayURL(server.baseURL + "/{{tenant}}")

        #expect(model.send(editor) == nil)
        #expect(editor.sendProblems.map(\.description).joined().contains("tenant"))
        #expect(server.requests.isEmpty)
        #expect(editor.lastResult == nil)
    }

    @Test func aSecretNotSetOnThisMacBlocksUntilItsValueIsSet() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        // As a teammate's clone has it: the binding is shared, its value is not.
        let token = VariableBinding(name: "token", value: .secret)
        #expect(await model.saveBindings([token], scope: .collection, in: collection))
        let item = try await addRequest("Me", url: server.baseURL + "/me", headers: [KeyValue(name: "Authorization", value: "Bearer {{token}}")], to: collection, in: model)
        let editor = try #require(model.editor(for: item))

        #expect(model.send(editor) == nil)
        #expect(editor.sendProblems.map(\.description).joined().contains("token"))
        #expect(server.requests.isEmpty)

        model.setSecretValue("t0k3n-value", for: token, scope: .collection, in: collection)
        await model.send(editor)?.value
        #expect(server.requests.first?.values("Authorization") == ["Bearer t0k3n-value"])
        let result = try #require(editor.lastResult)
        #expect(!result.resolution.redact("Bearer t0k3n-value").contains("t0k3n-value"))
        #expect(!(try allText(under: sandbox.directory)).contains("t0k3n-value"))
    }

    @Test func markingAVariableSecretMovesItsValueToTheKeychain() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let manifest = URL(filePath: collection.path).appending(path: "collection.json")
        let key = VariableBinding(name: "api_key", value: .literal("k-123456"))
        // Asked first; nothing is written until the user chooses.
        #expect(await !model.saveBindings([key], scope: .collection, in: collection))
        guard case .sensitive(let names, _, _, _) = model.variablePrompt else {
            Issue.record("Expected the credentials question, got \(String(describing: model.variablePrompt))")
            return
        }
        #expect(names == ["api_key"])
        #expect(!(try String(contentsOf: manifest, encoding: .utf8)).contains("k-123456"))

        #expect(await model.saveBindings([key], scope: .collection, in: collection, credentials: .plainText))
        #expect(try String(contentsOf: manifest, encoding: .utf8).contains("k-123456"))

        #expect(await model.storeInKeychain([key.id], in: model.bindings(.collection, in: collection), scope: .collection, collection: collection))
        #expect(!(try String(contentsOf: manifest, encoding: .utf8)).contains("k-123456"))
        #expect(sandbox.secrets.values == [SecretStore.account(collection: collection.id, binding: key.id): "k-123456"])
        #expect(model.bindings(.collection, in: collection).first?.isSecret == true)
        guard case .notice(_, let message) = model.variablePrompt else {
            Issue.record("Expected the Git history warning")
            return
        }
        #expect(message.contains("Git"))
    }

    @Test func aFailedKeychainWriteChangesNothing() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let manifest = URL(filePath: collection.path).appending(path: "collection.json")
        let key = VariableBinding(name: "api_key", value: .literal("k-123456"))
        #expect(await model.saveBindings([key], scope: .collection, in: collection, credentials: .plainText))
        let before = try Data(contentsOf: manifest)

        sandbox.secrets.fail { $0.write = true }
        #expect(await !model.storeInKeychain([key.id], in: model.bindings(.collection, in: collection), scope: .collection, collection: collection))
        #expect(try Data(contentsOf: manifest) == before)
        #expect(model.bindings(.collection, in: collection).first?.literal == "k-123456")
        #expect(sandbox.secrets.values.isEmpty)
    }

    @Test func aFileConflictAfterTheKeychainWriteRemovesTheNewKeychainItem() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching() // the external edit must not be picked up before the write
        let manifest = URL(filePath: collection.path).appending(path: "collection.json")
        let key = VariableBinding(name: "api_key", value: .literal("k-123456"))
        #expect(await model.saveBindings([key], scope: .collection, in: collection, credentials: .plainText))
        let bindings = model.bindings(.collection, in: collection)
        let external = try String(contentsOf: manifest, encoding: .utf8).replacingOccurrences(of: #""name" : "API""#, with: #""name" : "API (edited elsewhere)""#)
        try external.write(to: manifest, atomically: true, encoding: .utf8)

        #expect(await !model.storeInKeychain([key.id], in: bindings, scope: .collection, collection: collection))
        #expect(try String(contentsOf: manifest, encoding: .utf8) == external)
        #expect(sandbox.secrets.values.isEmpty)
        // The model shows the version on disk.
        #expect(collection.snapshot?.manifest.name == "API (edited elsewhere)")
    }

    @Test func aLocalValueIsSentButNeverWrittenToTheCollection() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let user = VariableBinding(name: "user", value: .literal("shared"))
        #expect(await model.saveBindings([user], scope: .collection, in: collection))
        let item = try await addRequest("Me", url: server.baseURL + "/me?u={{user}}", to: collection, in: model)
        let shared = try allText(under: URL(filePath: collection.path))

        model.setOverride("mine", for: user, in: collection)
        await model.send(try #require(model.editor(for: item)))?.value
        #expect(server.requests.first?.target == "/me?u=mine")
        #expect(try allText(under: URL(filePath: collection.path)) == shared)

        // A credential-looking local value is asked about first.
        let token = VariableBinding(name: "api_token", value: .literal(""))
        model.setOverride("abc123def", for: token, in: collection)
        guard case .sensitiveOverride = model.variablePrompt else {
            Issue.record("Expected the question about a plain-text credential")
            return
        }
        #expect(collection.overrides[token.id.uuidString] == nil)

        let relaunched = sandbox.model()
        await relaunched.restoreWorkspace()
        #expect(relaunched.collections.first?.overrides == [user.id.uuidString: "mine"])
    }

    @Test func duplicatingAnEnvironmentCopiesSecretValuesOnlyWhenAsked() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let token = VariableBinding(name: "token", value: .secret)
        let prod = try #require(await model.createEnvironment(named: "Prod", in: collection, variables: [token]))
        model.setSecretValue("prod-value", for: token, scope: .environment(prod.id), in: collection)

        await model.duplicateEnvironment(prod, in: collection, copySecretValues: false)
        let plain = try #require(collection.snapshot?.environments.first { $0.id != prod.id })
        let plainToken = try #require(plain.document.variables.first)
        #expect(plainToken.id != token.id)
        #expect(model.secretState(model.account(for: plainToken.id, scope: .environment(plain.id), in: collection)) == .missing)

        await model.duplicateEnvironment(prod, in: collection, copySecretValues: true)
        let copied = try #require(collection.snapshot?.environments.first { $0.id != prod.id && $0.id != plain.id })
        let copiedToken = try #require(copied.document.variables.first)
        #expect(sandbox.secrets.values[SecretStore.account(collection: collection.id, binding: copiedToken.id)] == "prod-value")
    }

    @Test func deletingAnEnvironmentNamesTheRequestsThatNeedIt() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let local = try #require(await model.createEnvironment(named: "Local", in: collection, variables: [VariableBinding(name: "host", value: .literal("localhost:8080"))]))
        _ = try await addRequest("Uses host", url: "http://{{host}}/health", to: collection, in: model)
        _ = try await addRequest("Fixed", url: "http://localhost/health", to: collection, in: model)
        #expect(model.requestsAffected(byDeleting: try #require(collection.snapshot?.environment(local.id)), in: collection) == ["Uses host"])
    }

    @Test func importingANameThatAlreadyExistsNeedsAChoice() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        #expect(await model.saveBindings([VariableBinding(name: "host", value: .literal("old"))], scope: .collection, in: collection))
        var rows = try VariableImport.parse("host=new\nAPI_TOKEN=abc123def\n").map(ImportRow.init)
        #expect(rows.map(\.secret) == [false, true])

        #expect(await !model.importVariables(rows, into: .collection, in: collection))
        #expect(model.bindings(.collection, in: collection).map(\.name) == ["host"])

        rows[0].duplicate = .replace
        #expect(await model.importVariables(rows, into: .collection, in: collection))
        let bindings = model.bindings(.collection, in: collection)
        #expect(bindings.map(\.name) == ["host", "API_TOKEN"])
        #expect(bindings[0].literal == "new")
        #expect(bindings[1].isSecret)
        #expect(sandbox.secrets.values[SecretStore.account(collection: collection.id, binding: bindings[1].id)] == "abc123def")
        #expect(!(try allText(under: URL(filePath: collection.path))).contains("abc123def"))
    }

    @Test func storeAsSecretsKeepsTheCredentialOutOfTheFileAndStillSendsIt() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.draft.name = "Me"
        editor.setDisplayURL(server.baseURL + "/me")
        editor.draft.http.headers = [KeyValue(name: "Authorization", value: "Bearer s3cr3t-value")]
        let pending = PendingSave(document: editor.draft, collection: collection.id, folder: nil)
        #expect(await model.commit(pending, from: editor) == nil)
        guard case .sensitive(_, let asked) = editor.savePrompt else {
            Issue.record("Expected the credentials prompt")
            return
        }

        _ = try #require(await model.storeCredentialsAsSecrets(asked, from: editor))
        let file = try #require(try sandbox.requestFiles(in: collection).first)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("Bearer {{authorization}}"))
        #expect(!(try allText(under: URL(filePath: collection.path))).contains("s3cr3t-value"))
        #expect(!editor.hasUnsavedChanges)

        await model.send(editor)?.value
        #expect(server.requests.first?.values("Authorization") == ["Bearer s3cr3t-value"])
        let shown = try #require(editor.lastResult).resolution.redact("Bearer s3cr3t-value")
        #expect(!shown.contains("s3cr3t-value"))
    }

    @Test func confirmBeforeSendingAsksFirst() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let prod = try #require(await model.createEnvironment(named: "Production", in: collection))
        await model.updateEnvironment(prod, in: collection) { $0.confirmBeforeSending = true }
        let editor = try #require(model.editor(for: try await addRequest("Health", url: server.baseURL + "/", to: collection, in: model)))

        #expect(model.send(editor) == nil)
        #expect(editor.confirmingSendIn == "Production")
        #expect(server.requests.isEmpty)
        await model.send(editor, confirmed: true)?.value
        #expect(server.requests.count == 1)
    }
}
