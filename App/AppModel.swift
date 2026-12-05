import AppKit
import Foundation
import Observation
import TavoKit

/// A collection directory listed in the sidebar. Its location is kept as bookmark data so the
/// entry survives the folder being moved or renamed.
@Observable
final class WorkspaceCollection: Identifiable {
    let id = UUID()
    var bookmark: Data
    var path: String
    var store: CollectionStore?
    var snapshot: CollectionSnapshot?
    /// Why the collection could not be opened, when it couldn't.
    var problem: String?

    init(bookmark: Data, path: String) {
        self.bookmark = bookmark
        self.path = path
    }

    var name: String { snapshot?.manifest.name ?? URL(fileURLWithPath: path).lastPathComponent }
}

/// Workspace state shared by all windows: open collections, scratch requests and request editors.
@Observable
final class AppModel {
    private(set) var collections: [WorkspaceCollection] = []
    private(set) var scratchItems: [SidebarItem] = []
    /// A cache filled lazily while views render, so it is not observed; views observe each editor.
    @ObservationIgnored private var editors: [SidebarItem: RequestEditor] = [:]
    /// Errors from opening or creating collections, shown as an alert.
    var alertMessage: String?

    private let defaults: UserDefaults
    private static let workspaceKey = "workspaceCollections"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        newScratch()
    }

    var hasUnsavedChanges: Bool { editors.values.contains { $0.hasUnsavedChanges } }

    // MARK: Editors

    @discardableResult
    func newScratch() -> SidebarItem {
        let document = RequestDocument(name: "Untitled Request", http: HTTPRequest())
        let item = SidebarItem.scratch(document.id)
        editors[item] = RequestEditor(item: item, document: document, saved: nil, restriction: nil)
        scratchItems.append(item)
        return item
    }

    /// The editor for a sidebar item, created from the collection snapshot on first use.
    func editor(for item: SidebarItem) -> RequestEditor? {
        if let editor = editors[item] { return editor }
        guard case .request(let collectionID, let requestID) = item,
              let entry = collection(collectionID)?.snapshot?.request(requestID)
        else { return nil }
        let editor = RequestEditor(item: item, document: entry.document, saved: entry.document, restriction: entry.restriction)
        editors[item] = editor
        return editor
    }

    /// The editor for an item only if it is already open (for unsaved-change markers).
    func openEditor(for item: SidebarItem) -> RequestEditor? {
        editors[item]
    }

    func collection(_ id: UUID) -> WorkspaceCollection? {
        collections.first { $0.id == id }
    }

    // MARK: Workspace

    func restoreWorkspace() async {
        let bookmarks = defaults.array(forKey: Self.workspaceKey) as? [Data] ?? []
        for bookmark in bookmarks {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale) {
                let collection = WorkspaceCollection(bookmark: bookmark, path: Self.canonicalPath(of: url))
                if stale, let fresh = try? url.bookmarkData() { collection.bookmark = fresh }
                collections.append(collection)
                await load(collection, at: url)
            } else {
                let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path ?? "Unknown location"
                let collection = WorkspaceCollection(bookmark: bookmark, path: path)
                collection.problem = "The folder was moved to the Trash or deleted, or its volume is not available."
                collections.append(collection)
            }
        }
        persistWorkspace()
    }

    /// Adds an existing collection directory to the sidebar.
    @discardableResult
    func addCollection(at url: URL) async -> WorkspaceCollection? {
        let path = Self.canonicalPath(of: url)
        if let existing = collections.first(where: { $0.path == path }) { return existing }
        do {
            let store = try await CollectionStore.open(at: url)
            let collection = WorkspaceCollection(bookmark: try url.bookmarkData(), path: path)
            collection.store = store
            collection.snapshot = await store.snapshot
            collections.append(collection)
            persistWorkspace()
            return collection
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
    }

    func createCollection(at url: URL) async -> WorkspaceCollection? {
        do {
            _ = try await CollectionStore.create(at: url, name: url.lastPathComponent)
        } catch {
            alertMessage = error.localizedDescription
            return nil
        }
        return await addCollection(at: url)
    }

    func hasUnsavedChanges(in collection: WorkspaceCollection) -> Bool {
        editors.contains { item, editor in
            if case .request(let id, _) = item { return id == collection.id && editor.hasUnsavedChanges }
            return false
        }
    }

    /// Removes the collection from the sidebar (the folder is untouched) and closes its editors.
    /// Their requests in flight are canceled: once the editor is gone nothing could show or stop them.
    func remove(_ collection: WorkspaceCollection) {
        collections.removeAll { $0.id == collection.id }
        editors = editors.filter { item, editor in
            guard case .request(let id, _) = item, id == collection.id else { return true }
            editor.cancel()
            return false
        }
        persistWorkspace()
    }

    private func load(_ collection: WorkspaceCollection, at url: URL) async {
        do {
            let store = try await CollectionStore.open(at: url)
            collection.store = store
            collection.snapshot = await store.snapshot
            collection.problem = nil
        } catch {
            collection.problem = error.localizedDescription
        }
    }

    /// One spelling per folder, so the same collection is recognised whether it was reached through a
    /// symlink, `/var` vs `/private/var`, or a resolved bookmark.
    private static func canonicalPath(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.standardizedFileURL.path
    }

    private func persistWorkspace() {
        defaults.set(collections.map(\.bookmark), forKey: Self.workspaceKey)
    }

    // MARK: Saving

    /// Saves a collection request in place, or asks for a destination when it is a scratch request.
    func save(_ editor: RequestEditor) async {
        guard case .request(let collectionID, _) = editor.item else {
            editor.isPresentingSaveSheet = true
            return
        }
        let folder = collection(collectionID)?.snapshot?.request(editor.draft.id)?.parent
        await commit(PendingSave(document: editor.draft, collection: collectionID, folder: folder), from: editor)
    }

    /// Commits a save. Returns the editor's sidebar item afterwards (it changes when a scratch request is saved).
    @discardableResult
    func commit(_ pending: PendingSave, from editor: RequestEditor, sensitiveValues: SensitiveValuesChoice = .refuse) async -> SidebarItem? {
        guard let collection = collection(pending.collection), let store = collection.store else {
            editor.savePrompt = .failed("The collection is not available.")
            return nil
        }
        var document = pending.document
        if sensitiveValues == .remove { document.http = document.http.removingSensitiveValues() }
        do {
            let entry = try await store.save(document, in: pending.folder, allowingSensitiveValues: sensitiveValues == .include)
            collection.snapshot = await store.snapshot
            let oldItem = editor.item
            editor.didSave(entry, in: collection.id, submittedName: pending.draftName)
            if oldItem != editor.item {
                editors[oldItem] = nil
                scratchItems.removeAll { $0 == oldItem }
                editors[editor.item] = editor
            }
            return editor.item
        } catch CollectionError.containsSensitiveValues(let names) {
            editor.savePrompt = .sensitive(names: names, pending: pending)
        } catch let error as CollectionError {
            if case .modifiedExternally = error {
                editor.savePrompt = .conflict(message: error.localizedDescription, pending: pending)
            } else if case .missing = error {
                editor.savePrompt = .conflict(message: error.localizedDescription, pending: pending)
            } else {
                editor.savePrompt = .failed(error.localizedDescription)
            }
        } catch {
            editor.savePrompt = .failed(error.localizedDescription)
        }
        return nil
    }

    /// After a conflict: leave the file on disk as it is and save the draft as a new request next to it.
    /// The store is not reloaded, so other open editors still detect external changes to their files.
    func saveAsCopy(_ pending: PendingSave, from editor: RequestEditor) async -> SidebarItem? {
        var copy = pending.document
        copy.id = UUID()
        copy.name += " copy"
        return await commit(PendingSave(document: copy, collection: pending.collection, folder: pending.folder, draftName: pending.draftName), from: editor)
    }
}

enum SensitiveValuesChoice {
    case refuse, remove, include
}

extension AppModel {
    func presentOpenPanel() async -> WorkspaceCollection? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a Tavo collection folder (it contains collection.json)."
        panel.prompt = "Open"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return await addCollection(at: url)
    }

    func presentNewCollectionPanel() async -> WorkspaceCollection? {
        let panel = NSSavePanel()
        panel.title = "New Collection"
        panel.message = "Tavo creates a folder with this name. Requests are saved as JSON files inside it."
        panel.nameFieldLabel = "Collection:"
        panel.nameFieldStringValue = "New Collection"
        panel.prompt = "Create"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return await createCollection(at: url)
    }
}
