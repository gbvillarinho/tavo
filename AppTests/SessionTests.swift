import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Tabs, and what a relaunch brings back. "Relaunch" is a second model reading the same support
/// directory and Keychain, restored the way the app delegate does it.
@MainActor
struct SessionTests {
    @Test func deletingScratchClosesEveryWindowAndDoesNotReturnAfterRelaunch() async throws {
        let sandbox = try TestSandbox()
        let model = await relaunch(sandbox)
        let first = model.session(for: UUID())
        let item = try #require(first.selection)
        let second = model.session(for: UUID())
        model.open(item, in: second, preview: false)
        try #require(model.openEditor(for: item)).setDisplayURL("https://example.com")

        model.removeScratch(item)
        #expect(!model.scratchItems.contains(item))
        #expect(model.openEditor(for: item) == nil)
        #expect(!first.tabs.contains { $0.item == item })
        #expect(!second.tabs.contains { $0.item == item })
        try model.writeSession()

        let restored = await relaunch(sandbox)
        let restoredFirst = restored.session(for: first.id)
        #expect(restoredFirst.tabs.isEmpty)
        #expect(!restored.scratchItems.contains(item))
    }

    func relaunch(_ sandbox: TestSandbox) async -> AppModel {
        let model = sandbox.model()
        await model.restoreWorkspace()
        model.restoreSession()
        return model
    }

    @Test func relaunchRestoresWindowsTabsAndDraftsWithoutSendingAnything() async throws {
        let server = try await CaptureServer()
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = await relaunch(sandbox)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let window = UUID()
        let session = model.session(for: window)
        let scratch = try #require(session.selection.flatMap(model.editor(for:)))
        scratch.setDisplayURL(server.baseURL + "/scratch")
        let a = try await addRequest("A", url: server.baseURL + "/a", to: collection, in: model)
        let b = try await addRequest("B", url: server.baseURL + "/b", to: collection, in: model)
        model.open(a, in: session, preview: false)
        try #require(model.editor(for: a)).draft.http.method = "PUT"
        model.open(b, in: session, preview: true)
        try model.writeSession()

        let relaunched = await relaunch(sandbox)
        #expect(relaunched.takePendingWindowIDs() == [window])
        let restored = relaunched.session(for: window)
        #expect(restored.tabs == session.tabs)
        #expect(restored.tabs.map(\.isPreview) == [false, false, true])
        #expect(restored.selection == b)
        let draft = try #require(relaunched.editor(for: a))
        #expect(draft.draft.http.method == "PUT")
        #expect(draft.hasUnsavedChanges)
        #expect(draft.fileState == .current)
        #expect(relaunched.scratchItems.compactMap(relaunched.openEditor(for:)).map(\.draft.http.url) == [server.baseURL + "/scratch"])
        #expect(server.requests.isEmpty)
    }

    @Test func typedCredentialsAreNeverWrittenToTheSession() async throws {
        let sandbox = try TestSandbox()
        let model = await relaunch(sandbox)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let session = model.session(for: UUID())
        let scratch = try #require(session.selection.flatMap(model.editor(for:)))
        scratch.draft.http.headers = [KeyValue(name: "Authorization", value: "Bearer typed-s3cr3t")]
        // A credential the user chose to save in the file is read back from it.
        let saved = try await addRequest("Saved", url: "http://localhost/", headers: [KeyValue(name: "Authorization", value: "Bearer file-s3cr3t")], to: collection, in: model)
        model.open(saved, in: session, preview: false)
        try #require(model.editor(for: saved)).draft.http.method = "PATCH"

        #expect(model.credentialsLostOnQuit() == ["Authorization (header) in “Untitled Request”"])
        try model.writeSession()
        let file = sandbox.support.appending(path: SessionFile.fileName)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("typed-s3cr3t"))
        #expect(!text.contains("file-s3cr3t"))
        let mode = try #require(FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber).intValue & 0o777
        #expect(mode == 0o600)

        let relaunched = await relaunch(sandbox)
        let restoredScratch = try #require(relaunched.scratchItems.first.flatMap(relaunched.openEditor(for:)))
        #expect(restoredScratch.draft.http.headers.map(\.value) == [""])
        #expect(restoredScratch.droppedCredentials == ["Authorization (header)"])
        let restoredSaved = try #require(relaunched.openEditor(for: saved))
        #expect(restoredSaved.draft.http.headers.map(\.value) == ["Bearer file-s3cr3t"])
        #expect(restoredSaved.draft.http.method == "PATCH")
        #expect(restoredSaved.droppedCredentials.isEmpty)
    }

    @Test func aDraftWhoseFileChangedWhileTavoWasClosedOpensAsAConflict() async throws {
        let sandbox = try TestSandbox()
        let model = await relaunch(sandbox)
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let item = try await addRequest("Health", url: "http://localhost/health", to: collection, in: model)
        try #require(model.editor(for: item)).draft.http.method = "PUT"
        try model.writeSession()
        let file = try fileURL(of: item, in: collection)
        let external = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "/health", with: "/status")
        try external.write(to: file, atomically: true, encoding: .utf8)

        let relaunched = await relaunch(sandbox)
        let editor = try #require(relaunched.editor(for: item))
        #expect(editor.fileState == .changedOnDisk)
        #expect(editor.draft.http.method == "PUT")
        #expect(editor.hasUnsavedChanges)

        await relaunched.save(editor)
        guard case .conflict(_, let pending, let canReplace) = editor.savePrompt else {
            Issue.record("Expected a conflict, got \(String(describing: editor.savePrompt))")
            return
        }
        #expect(canReplace)
        #expect(try String(contentsOf: file, encoding: .utf8) == external)

        _ = try #require(await relaunched.commit(pending, from: editor, replacing: true))
        #expect(try String(contentsOf: file, encoding: .utf8).contains(#""method" : "PUT""#))
        #expect(editor.fileState == .current)
        #expect(!editor.hasUnsavedChanges)
    }

    @Test func aMovedCollectionCanBeRelinkedAndKeepsItsSecrets() async throws {
        let sandbox = try TestSandbox()
        let model = await relaunch(sandbox)
        let original = sandbox.directory.appending(path: "API")
        let collection = try #require(await model.createCollection(at: original))
        let token = VariableBinding(name: "token", value: .secret)
        #expect(await model.saveBindings([token], scope: .collection, in: collection))
        model.setSecretValue("kept", for: token, scope: .collection, in: collection)
        // Copied elsewhere and the original deleted: its bookmark can't follow it.
        let moved = sandbox.directory.appending(path: "Elsewhere")
        try FileManager.default.copyItem(at: original, to: moved)
        try FileManager.default.removeItem(at: original)

        let relaunched = await relaunch(sandbox)
        let known = try #require(relaunched.collections.first)
        #expect(known.snapshot == nil)
        #expect(await relaunched.addCollection(at: moved) == nil)
        #expect(relaunched.collectionPrompt?.canRelink == true)
        let relinked = try #require(await relaunched.addCollection(at: moved, identity: .relink))
        #expect(relinked === known)
        #expect(relaunched.secretState(relaunched.account(for: token.id, scope: .collection, in: relinked)) == .hidden)

        // A copy of a collection that is open starts without this Mac's values.
        let copy = sandbox.directory.appending(path: "Copy")
        try FileManager.default.copyItem(at: moved, to: copy)
        #expect(await relaunched.addCollection(at: copy) == nil)
        #expect(relaunched.collectionPrompt?.canRelink == false)
        let separate = try #require(await relaunched.addCollection(at: copy, identity: .separate))
        #expect(separate.id != relinked.id)
        #expect(relaunched.secretState(relaunched.account(for: token.id, scope: .collection, in: separate)) == .missing)
    }

    @Test func collectionsSavedByTheFirstVersionAreKept() async throws {
        let sandbox = try TestSandbox()
        let folder = sandbox.directory.appending(path: "API")
        _ = try await CollectionStore.create(at: folder, name: "API")
        // M1 kept only a list of bookmarks in UserDefaults.
        sandbox.defaults.set([try folder.bookmarkData()], forKey: "workspaceCollections")

        let model = await relaunch(sandbox)
        #expect(model.collections.map(\.name) == ["API"])
        #expect(model.collections.first?.path == folder.path)
        #expect(FileManager.default.fileExists(atPath: sandbox.support.appending(path: LocalStorage.stateFileName).path))
    }

    @Test func previewTabsAreReplacedUntilEditedAndDirtyTabsAskBeforeClosing() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let a = try await addRequest("A", url: "http://localhost/a", to: collection, in: model)
        let b = try await addRequest("B", url: "http://localhost/b", to: collection, in: model)
        let c = try await addRequest("C", url: "http://localhost/c", to: collection, in: model)
        let session = model.session(for: UUID())
        let scratch = try #require(session.selection)

        model.open(a, in: session, preview: true)
        model.open(b, in: session, preview: true)
        #expect(session.tabs.map(\.item) == [scratch, b])
        #expect(model.openEditor(for: a) == nil)

        try #require(model.editor(for: b)).draft.http.method = "DELETE"
        model.open(c, in: session, preview: true)
        #expect(session.tabs.map(\.item) == [scratch, b, c])
        #expect(model.closingNeedsConfirmation(b, in: session))
        #expect(!model.closingNeedsConfirmation(c, in: session))

        model.close(c, in: session)
        #expect(session.selection == b)
        model.reopenClosedTab(in: session)
        #expect(session.tabs.map(\.item) == [scratch, b, c])
        #expect(session.tabs.last?.isPreview == false)
        #expect(session.selection == c)

        // Closing without discarding keeps unsaved work; Don't Save drops it and leaves the file alone.
        let file = try fileURL(of: b, in: collection)
        let before = try Data(contentsOf: file)
        model.close(b, in: session)
        #expect(model.openEditor(for: b)?.draft.http.method == "DELETE")
        model.open(b, in: session, preview: false)
        model.close(b, in: session, discarding: true)
        #expect(model.openEditor(for: b) == nil)
        #expect(try Data(contentsOf: file) == before)
    }
}
