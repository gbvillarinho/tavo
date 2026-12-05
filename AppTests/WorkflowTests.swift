import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// The first-launch journey and the rules around it, driven through the model the views use.
/// "Relaunch" is a second `AppModel` reading the same defaults suite, as a new process would.
@MainActor
struct WorkflowTests {
    @Test func composeSendSaveRelaunchAndReopen() async throws {
        let sandbox = try TestSandbox()
        let server = try await CaptureServer { _ in .text(#"{"users":[]}"#, headers: [("Content-Type", "application/json")]) }
        defer { server.stop() }

        let model = AppModel(defaults: sandbox.defaults)
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.draft.name = "Create user"
        editor.draft.http.method = "POST"
        editor.setDisplayURL(server.baseURL + "/users?page=2&tag=a&tag=b")
        editor.draft.http.headers = [
            KeyValue(name: "Accept", value: "application/json"),
            KeyValue(name: "X-Debug", value: "1", enabled: false),
        ]
        editor.draft.http.body = .text(#"{"name":"Ada"}"#, contentType: "application/json")

        await editor.send()?.value
        let response = try #require(editor.lastExecution?.response)
        #expect(response.statusCode == 200)
        #expect(String(decoding: response.body, as: UTF8.self) == #"{"users":[]}"#)
        let sent = try #require(server.requests.first)
        #expect(sent.method == "POST")
        #expect(sent.target == "/users?page=2&tag=a&tag=b")
        #expect(sent.values("X-Debug").isEmpty)
        #expect(String(decoding: sent.body, as: UTF8.self) == #"{"name":"Ada"}"#)

        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Users API")))
        let pending = PendingSave(document: editor.draft, collection: collection.id, folder: nil)
        let item = try #require(await model.commit(pending, from: editor))
        #expect(item == .request(collection: collection.id, request: editor.draft.id))
        #expect(!editor.isScratch)
        #expect(!editor.hasUnsavedChanges)
        #expect(model.scratchItems.isEmpty)
        #expect(try sandbox.requestFiles(in: collection).map(\.lastPathComponent) == ["create-user.request.json"])

        let relaunched = AppModel(defaults: sandbox.defaults)
        await relaunched.restoreWorkspace()
        let reopened = try #require(relaunched.collections.first)
        #expect(reopened.name == "Users API")
        let entry = try #require(reopened.snapshot?.requests.first)
        let reopenedEditor = try #require(relaunched.editor(for: .request(collection: reopened.id, request: entry.id)))
        #expect(reopenedEditor.draft == editor.draft)
        #expect(!reopenedEditor.hasUnsavedChanges)

        await reopenedEditor.send()?.value
        #expect(server.requests.count == 2)
        #expect(server.requests.last == sent)
    }

    @Test func aFailedSendKeepsThePreviousResponseSeparate() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let editor = scratchEditor(url: server.baseURL + "/")

        await editor.send()?.value
        let first = try #require(editor.lastExecution)
        #expect(first.response?.statusCode == 200)

        editor.setDisplayURL("http://127.0.0.1:\(try await unusedLoopbackPort())/")
        await editor.send()?.value
        #expect(editor.lastExecution?.failure?.category == .connection)
        #expect(editor.lastExecution?.id != first.id)
        #expect(editor.lastResponse?.id == first.id)
    }

    @Test func editingAfterASendMarksTheResultStale() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let editor = scratchEditor(url: server.baseURL + "/")

        await editor.send()?.value
        #expect(!editor.resultIsStale)
        editor.draft.http.headers.append(KeyValue(name: "X-New", value: "1"))
        #expect(editor.resultIsStale)
        editor.draft.http.headers.removeLast()
        #expect(!editor.resultIsStale)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancelStopsTheRequestInFlight() async throws {
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let server = try await CaptureServer { _ in
            arrived.yield()
            return .withheld
        }
        defer { server.stop() }
        let editor = scratchEditor(url: server.baseURL + "/slow")

        let task = try #require(editor.send())
        #expect(editor.isRunning)
        for await _ in arrivals { break }
        editor.cancel()
        await task.value
        #expect(editor.lastExecution?.failure?.category == .canceled)
        #expect(!editor.isRunning)
    }

    @Test func credentialsStayOutOfTheFileUnlessIncluded() async throws {
        let sandbox = try TestSandbox()
        let model = AppModel(defaults: sandbox.defaults)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.draft.name = "Me"
        editor.setDisplayURL("https://api.example.test/me?access_token=abc123")
        editor.draft.http.headers = [KeyValue(name: "Authorization", value: "Bearer s3cr3t")]
        let pending = PendingSave(document: editor.draft, collection: collection.id, folder: nil)

        #expect(await model.commit(pending, from: editor) == nil)
        guard case .sensitive(let names, _) = editor.savePrompt else {
            Issue.record("Expected the user to be asked about credentials, got \(String(describing: editor.savePrompt))")
            return
        }
        #expect(names == ["Authorization (header)", "access_token (query parameter)"])
        #expect(try sandbox.requestFiles(in: collection).isEmpty)

        _ = try #require(await model.commit(pending, from: editor, sensitiveValues: .remove))
        let file = try #require(try sandbox.requestFiles(in: collection).first)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("s3cr3t"))
        #expect(!text.contains("abc123"))
        #expect(text.contains("Authorization"))
        // The editor keeps the values and shows that they are not in the file.
        #expect(editor.draft.http.headers.first?.value == "Bearer s3cr3t")
        #expect(editor.hasUnsavedChanges)
    }

    @Test func aRenameMadeWhileTheSaveIsPendingIsKept() async throws {
        let sandbox = try TestSandbox()
        let model = AppModel(defaults: sandbox.defaults)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.draft.name = "Me"
        editor.draft.http.headers = [KeyValue(name: "Authorization", value: "Bearer s3cr3t")]
        _ = try #require(await model.commit(PendingSave(document: editor.draft, collection: collection.id, folder: nil), from: editor, sensitiveValues: .include))

        // Submitted as "Me v2"; while the credentials prompt is open the user renames it again.
        editor.draft.name = "Me v2"
        await model.save(editor)
        guard case .sensitive(_, let pending) = editor.savePrompt else {
            Issue.record("Expected the credentials prompt, got \(String(describing: editor.savePrompt))")
            return
        }
        editor.draft.name = "Me v3"
        _ = try #require(await model.commit(pending, from: editor, sensitiveValues: .include))

        #expect(editor.draft.name == "Me v3")
        #expect(editor.hasUnsavedChanges)
        let file = try #require(try sandbox.requestFiles(in: collection).first)
        #expect(try String(contentsOf: file, encoding: .utf8).contains(#""name" : "Me v2""#))

        // Without an intervening edit the saved name is adopted and nothing is left unsaved.
        await model.save(editor)
        guard case .sensitive(_, let again) = editor.savePrompt else {
            Issue.record("Expected the credentials prompt, got \(String(describing: editor.savePrompt))")
            return
        }
        _ = try #require(await model.commit(again, from: editor, sensitiveValues: .include))
        #expect(editor.draft.name == "Me v3")
        #expect(!editor.hasUnsavedChanges)
    }

    @Test(.timeLimit(.minutes(1)))
    func removingACollectionCancelsItsRunningRequests() async throws {
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let server = try await CaptureServer { _ in
            arrived.yield()
            return .withheld
        }
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = AppModel(defaults: sandbox.defaults)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let scratch = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        scratch.draft.name = "Slow"
        scratch.setDisplayURL(server.baseURL + "/slow")
        let item = try #require(await model.commit(PendingSave(document: scratch.draft, collection: collection.id, folder: nil), from: scratch))
        let editor = try #require(model.editor(for: item))

        let task = try #require(editor.send())
        for await _ in arrivals { break }
        model.remove(collection)
        await task.value

        #expect(editor.lastExecution?.failure?.category == .canceled)
        #expect(!editor.isRunning)
        #expect(model.openEditor(for: item) == nil)
    }

    @Test func aFileChangedOutsideTavoIsNeverOverwritten() async throws {
        let sandbox = try TestSandbox()
        let model = AppModel(defaults: sandbox.defaults)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let editor = try #require(model.scratchItems.first.flatMap(model.editor(for:)))
        editor.draft.name = "Health"
        editor.setDisplayURL("http://localhost:8080/health")
        _ = try #require(await model.commit(PendingSave(document: editor.draft, collection: collection.id, folder: nil), from: editor))
        let file = try #require(try sandbox.requestFiles(in: collection).first)
        let originalID = editor.draft.id

        let external = Data(#"{ "edited": "in another editor" }"#.utf8)
        try external.write(to: file)
        editor.draft.name = "Health check"
        await model.save(editor)

        guard case .conflict(_, let pending) = editor.savePrompt else {
            Issue.record("Expected a conflict, got \(String(describing: editor.savePrompt))")
            return
        }
        #expect(try Data(contentsOf: file) == external)

        let copy = try #require(await model.saveAsCopy(pending, from: editor))
        #expect(try Data(contentsOf: file) == external)
        #expect(editor.item == copy)
        #expect(editor.draft.id != originalID)
        #expect(editor.draft.name == "Health check copy")
        #expect(!editor.hasUnsavedChanges)
        #expect(try sandbox.requestFiles(in: collection).count == 2)
    }

    @Test func relaunchFollowsAMovedCollectionAndReportsADeletedOne() async throws {
        let sandbox = try TestSandbox()
        let model = AppModel(defaults: sandbox.defaults)
        _ = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Moved")))
        _ = try #require(await model.createCollection(at: sandbox.directory.appending(path: "Deleted")))
        try FileManager.default.moveItem(at: sandbox.directory.appending(path: "Moved"), to: sandbox.directory.appending(path: "Renamed"))
        try FileManager.default.removeItem(at: sandbox.directory.appending(path: "Deleted"))

        let relaunched = AppModel(defaults: sandbox.defaults)
        await relaunched.restoreWorkspace()
        try #require(relaunched.collections.count == 2)
        let moved = relaunched.collections[0]
        #expect(moved.path == sandbox.directory.appending(path: "Renamed").path)
        #expect(moved.snapshot?.manifest.name == "Moved")
        let deleted = relaunched.collections[1]
        #expect(deleted.snapshot == nil)
        #expect(deleted.problem != nil)
        #expect(deleted.path.hasSuffix("/Deleted"))

        // Opening the moved folder again finds the existing entry instead of adding a second one.
        let reopened = await relaunched.addCollection(at: sandbox.directory.appending(path: "Renamed"))
        #expect(reopened === moved)
        #expect(relaunched.collections.count == 2)
    }
}
