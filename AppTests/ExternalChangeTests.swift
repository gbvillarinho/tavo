import Foundation
import Testing
import TavoKit
import TavoTestSupport
@testable import Tavo

/// Collection files changed by other programs (an editor, Git, Finder), and changes made from the
/// sidebar. Most tests rescan explicitly so they don't depend on watcher timing; one checks the watcher.
@MainActor
struct ExternalChangeTests {
    @Test func aCleanEditorTakesTheChangeAndAnEditedOneShowsTheConflict() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let clean = try #require(model.editor(for: try await addRequest("Clean", url: "http://localhost/clean", to: collection, in: model)))
        let edited = try #require(model.editor(for: try await addRequest("Edited", url: "http://localhost/edited", to: collection, in: model)))
        edited.draft.http.method = "PUT"
        for editor in [clean, edited] {
            let file = try fileURL(of: editor.item, in: collection)
            try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "http://localhost/", with: "http://example.test/")
                .write(to: file, atomically: true, encoding: .utf8)
        }
        let editedFile = try Data(contentsOf: try fileURL(of: edited.item, in: collection))

        await model.refresh(collection)
        #expect(clean.draft.http.url == "http://example.test/clean")
        #expect(!clean.hasUnsavedChanges)
        #expect(clean.fileState == .current)
        #expect(edited.fileState == .changedOnDisk)
        #expect(edited.draft.http.url == "http://localhost/edited")
        #expect(edited.draft.http.method == "PUT")

        // Keep Mine, then Save: still refused, because the file is not the version the draft is based on.
        edited.keepsMineOverDisk = true
        await model.save(edited)
        guard case .conflict = edited.savePrompt else {
            Issue.record("Expected a conflict, got \(String(describing: edited.savePrompt))")
            return
        }
        #expect(try Data(contentsOf: try fileURL(of: edited.item, in: collection)) == editedFile)

        model.reloadFromDisk(edited)
        #expect(edited.draft.http.url == "http://example.test/edited")
        #expect(edited.draft.http.method == "GET")
        #expect(edited.fileState == .current)
        #expect(!edited.hasUnsavedChanges)
    }

    @Test func aDeletedFileKeepsTheTabAndItsDraft() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        collection.stopWatching()
        let item = try await addRequest("Health", url: "http://localhost/health", to: collection, in: model)
        guard case .request(_, let id) = item else { return }
        let folder = try #require(await model.createFolder(named: "Status", in: nil, of: collection))
        await model.move(id, to: folder, at: 0, in: collection)
        let session = model.session(for: UUID())
        model.open(item, in: session, preview: false)
        let editor = try #require(model.editor(for: item))
        editor.draft.http.method = "PUT"
        let file = try fileURL(of: item, in: collection)
        try FileManager.default.removeItem(at: file)

        await model.refresh(collection)
        #expect(editor.fileState == .deleted)
        #expect(session.tabs.contains { $0.item == item })
        #expect(editor.draft.http.method == "PUT")

        await model.save(editor)
        #expect(editor.fileState == .current)
        #expect(collection.snapshot?.request(id)?.parent == folder)
        #expect(try String(contentsOf: try fileURL(of: item, in: collection), encoding: .utf8).contains(#""method" : "PUT""#))
    }

    @Test(.timeLimit(.minutes(1)))
    func theWatcherPicksUpAnEditMadeByAnotherProgram() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let item = try await addRequest("Health", url: "http://localhost/health", to: collection, in: model)
        let editor = try #require(model.editor(for: item))
        let file = try fileURL(of: item, in: collection)
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: #""Health""#, with: #""Renamed elsewhere""#)
            .write(to: file, atomically: true, encoding: .utf8)

        while editor.draft.name != "Renamed elsewhere" {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!editor.hasUnsavedChanges)
    }

    @Test func renamingFromTheSidebarKeepsTheDraft() async throws {
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let item = try await addRequest("Health", url: "http://localhost/health", to: collection, in: model)
        let editor = try #require(model.editor(for: item))
        editor.draft.http.method = "PUT"

        guard case .request(_, let id) = item else { return }
        await model.renameRequest(id, to: "Status", in: collection)
        #expect(editor.draft.name == "Status")
        #expect(editor.draft.http.method == "PUT")
        #expect(editor.saved?.http.method == "GET")
        #expect(editor.fileState == .current)
        #expect(try String(contentsOf: try fileURL(of: item, in: collection), encoding: .utf8).contains(#""name" : "Status""#))

        await model.save(editor)
        #expect(editor.savePrompt == nil)
        #expect(!editor.hasUnsavedChanges)
    }

    @Test(.timeLimit(.minutes(1)))
    func deletingAFolderClosesItsTabsAndCancelsItsRequests() async throws {
        let (arrivals, arrived) = AsyncStream.makeStream(of: Void.self)
        let server = try await CaptureServer { _ in
            arrived.yield()
            return .withheld
        }
        defer { server.stop() }
        let sandbox = try TestSandbox()
        let model = sandbox.model()
        let collection = try #require(await model.createCollection(at: sandbox.directory.appending(path: "API")))
        let folder = try #require(await model.createFolder(named: "Users", in: nil, of: collection))
        let item = try await addRequest("Slow", url: server.baseURL + "/slow", to: collection, in: model)
        guard case .request(_, let id) = item else { return }
        let session = model.session(for: UUID())
        model.open(item, in: session, preview: false)
        let editor = try #require(model.editor(for: item))

        // Moving keeps the tab: ids don't change.
        await model.move(id, to: folder, at: 0, in: collection)
        #expect(collection.snapshot?.request(id)?.parent == folder)
        #expect(session.tabs.contains { $0.item == item })

        let task = try #require(model.send(editor))
        for await _ in arrivals { break }
        let trashed = try #require(await model.delete(folder, in: collection))
        defer { try? FileManager.default.removeItem(at: trashed) }
        await task.value
        #expect(editor.lastExecution?.failure?.category == .canceled)
        #expect(!session.tabs.contains { $0.item == item })
        #expect(model.openEditor(for: item) == nil)
    }
}
