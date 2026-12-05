import AppKit
import Foundation
import Observation
import TavoKit

/// A collection directory listed in the sidebar. Its location is kept as bookmark data so the
/// entry survives the folder being moved or renamed.
@Observable
final class WorkspaceCollection: Identifiable {
    /// This Mac's identity for the collection, persisted in local.json. Keychain values, local overrides
    /// and open tabs are keyed by it, so a copy of the same collection never shares them by accident.
    let id: UUID
    var manifestID: UUID?
    var bookmark: Data
    var path: String
    var store: CollectionStore?
    var snapshot: CollectionSnapshot?
    /// Why the collection could not be opened, when it couldn't.
    var problem: String?
    /// Shared by all windows; each Send captures the one in effect.
    var activeEnvironment: UUID?
    /// This Mac's values for shared literal variables, keyed by binding id.
    var overrides: [String: String]
    @ObservationIgnored var watcher: DirectoryWatcher?
    @ObservationIgnored var watchTask: Task<Void, Never>?

    init(local: LocalCollection) {
        id = local.id
        manifestID = local.manifestID
        bookmark = local.bookmark
        path = local.path
        activeEnvironment = local.activeEnvironment
        overrides = local.overrides
    }

    var name: String { snapshot?.manifest.name ?? URL(fileURLWithPath: path).lastPathComponent }

    var local: LocalCollection {
        LocalCollection(id: id, manifestID: manifestID, bookmark: bookmark, path: path, activeEnvironment: activeEnvironment, overrides: overrides)
    }

    var overrideValues: [UUID: String] { local.overrideValues }

    /// The selected environment, if it still exists.
    var activeEnvironmentEntry: EnvironmentEntry? { activeEnvironment.flatMap { snapshot?.environment($0) } }

    func stopWatching() {
        watchTask?.cancel()
        watcher?.stop()
        watcher = nil
    }
}

/// A choice needed when a folder being opened holds a collection this Mac already knows.
struct CollectionPrompt: Identifiable {
    let url: URL
    let existing: WorkspaceCollection
    var id: URL { url }
    /// The known entry's folder can't be found: the opened folder is probably it, moved.
    var canRelink: Bool { existing.snapshot == nil }
}

enum CollectionIdentityChoice {
    /// Use the known entry's identity (Keychain values, overrides, tabs) for the folder at its new place.
    case relink
    /// Treat the folder as a separate copy with its own identity.
    case separate
}

/// Workspace state shared by all windows: open collections, scratch requests, request editors, global
/// variables and the window sessions.
@Observable
final class AppModel {
    private(set) var collections: [WorkspaceCollection] = []
    var scratchItems: [SidebarItem] = []
    /// A cache filled lazily while views render, so it is not observed; views observe each editor.
    @ObservationIgnored var editors: [SidebarItem: RequestEditor] = [:]
    /// Errors from opening or creating collections, shown as an alert.
    var alertMessage: String?
    var collectionPrompt: CollectionPrompt?
    /// A question or notice about a variable change (credential-like values, Keychain failures).
    var variablePrompt: VariablePrompt?
    /// Global variables, kept in local.json (never in a collection).
    var globals: [VariableBinding] = []
    /// One per open window.
    var sessions: [WindowSession] = []
    /// Set once the workspace and last session have been restored; windows wait for it.
    var isRestored = false
    /// Incremented whenever a Keychain value changes, so previews that depend on presence update.
    var secretsRevision = 0
    @ObservationIgnored var secretPresence: [String: SecretLookup] = [:]
    @ObservationIgnored var removedCollections: [LocalCollection] = []
    @ObservationIgnored var pendingWindows: [SessionFile.Window] = []
    @ObservationIgnored var isTerminating = false
    @ObservationIgnored var autosaveTask: Task<Void, Never>?
    /// local.json exists but could not be read: it is never overwritten, to keep what it holds.
    @ObservationIgnored private var localStateUnreadable = false

    let defaults: UserDefaults
    let supportDirectory: URL
    let secrets: SecretStore
    private static let workspaceKey = "workspaceCollections"

    init(defaults: UserDefaults = .standard, supportDirectory: URL = LocalStorage.defaultDirectory(), secrets: SecretStore = .keychain()) {
        self.defaults = defaults
        self.supportDirectory = supportDirectory
        self.secrets = secrets
        newScratch()
    }

    var journalDirectory: URL { supportDirectory.appendingPathComponent("Journal", isDirectory: true) }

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
        let editor = RequestEditor(item: item, entry: entry)
        editors[item] = editor
        return editor
    }

    /// The editor for an item only if it is already open (for unsaved-change markers).
    func openEditor(for item: SidebarItem) -> RequestEditor? {
        editors[item]
    }

    /// Forgets an editor: its request in flight is canceled, since nothing could show or stop it.
    func discardEditor(_ item: SidebarItem) {
        editors.removeValue(forKey: item)?.cancel()
        scratchItems.removeAll { $0 == item }
    }

    func collection(_ id: UUID) -> WorkspaceCollection? {
        collections.first { $0.id == id }
    }

    // MARK: Workspace

    /// Reads local.json (or, the first time, M1's list of bookmarks) and opens the collections.
    func restoreWorkspace() async {
        var state = LocalState()
        do {
            if let stored = try LocalStorage.read(LocalState.self, named: LocalStorage.stateFileName, in: supportDirectory) {
                state = stored
            } else {
                state = migratedState()
            }
        } catch {
            localStateUnreadable = true
            alertMessage = "Tavo's local settings could not be read, so collections, global variables and environment choices from before are not shown. The file is left untouched: \(supportDirectory.appendingPathComponent(LocalStorage.stateFileName).path). \(error.localizedDescription)"
        }
        globals = state.globals
        removedCollections = state.collections.filter { !$0.inSidebar }
        for local in state.collections where local.inSidebar {
            let collection = WorkspaceCollection(local: local)
            var stale = false
            if let url = try? URL(resolvingBookmarkData: local.bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale) {
                collection.path = Self.canonicalPath(of: url)
                if stale, let fresh = try? url.bookmarkData() { collection.bookmark = fresh }
                collections.append(collection)
                await load(collection, at: url)
            } else {
                collection.problem = "The folder was moved to the Trash or deleted, or its volume is not available."
                collections.append(collection)
            }
        }
        persistLocal()
    }

    /// M1 kept only bookmarks in UserDefaults; each becomes a workspace entry with a new local identity.
    private func migratedState() -> LocalState {
        let bookmarks = defaults.array(forKey: Self.workspaceKey) as? [Data] ?? []
        return LocalState(collections: bookmarks.map { bookmark in
            let path = URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path ?? "Unknown location"
            return LocalCollection(manifestID: nil, bookmark: bookmark, path: path)
        })
    }

    /// Adds an existing collection directory to the sidebar. If this Mac already knows the collection
    /// (same id in collection.json) and that entry is still listed, `identity` says whether the folder
    /// is that entry moved (`relink`) or a copy (`separate`); without it the user is asked.
    @discardableResult
    func addCollection(at url: URL, identity: CollectionIdentityChoice? = nil) async -> WorkspaceCollection? {
        let path = Self.canonicalPath(of: url)
        if let existing = collections.first(where: { $0.path == path }) { return existing }
        do {
            let store = try await CollectionStore.open(at: url, journalDirectory: journalDirectory)
            let issues = try await store.recoverInterruptedOperations()
            let snapshot = await store.snapshot
            let manifestID = snapshot.manifest.id
            let bookmark = try url.bookmarkData()
            var local = LocalCollection(manifestID: manifestID, bookmark: bookmark, path: path)
            if let known = collections.first(where: { $0.manifestID == manifestID }) {
                switch identity {
                case nil:
                    collectionPrompt = CollectionPrompt(url: url, existing: known)
                    return nil
                case .relink:
                    known.bookmark = bookmark
                    known.path = path
                    attach(store, snapshot: snapshot, to: known)
                    reportRecovery(issues, in: known)
                    persistLocal()
                    return known
                case .separate:
                    break
                }
            } else if let index = removedCollections.lastIndex(where: { $0.manifestID == manifestID }) {
                // Added again: it keeps its Keychain values, overrides and environment.
                local = removedCollections.remove(at: index)
                local.bookmark = bookmark
                local.path = path
                local.inSidebar = true
            }
            let collection = WorkspaceCollection(local: local)
            collections.append(collection)
            attach(store, snapshot: snapshot, to: collection)
            reportRecovery(issues, in: collection)
            persistLocal()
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

    /// Removes the collection from the sidebar (the folder is untouched) and closes its editors and tabs.
    /// Its local identity is remembered, so adding it again finds its Keychain values.
    func remove(_ collection: WorkspaceCollection) {
        collections.removeAll { $0.id == collection.id }
        collection.stopWatching()
        var local = collection.local
        local.inSidebar = false
        removedCollections.append(local)
        for item in editors.keys {
            if case .request(let id, _) = item, id == collection.id { discardEditor(item) }
        }
        for session in sessions {
            session.tabs.removeAll { if case .request(let id, _) = $0.item { id == collection.id } else { false } }
            session.closed.removeAll { if case .request(let id, _) = $0 { id == collection.id } else { false } }
            if !session.tabs.contains(where: { $0.item == session.selection }) { session.selection = session.tabs.last?.item }
        }
        for editor in editors.values where editor.variableCollection == collection.id { editor.variableCollection = nil }
        persistLocal()
    }

    private func load(_ collection: WorkspaceCollection, at url: URL) async {
        do {
            let store = try await CollectionStore.open(at: url, journalDirectory: journalDirectory)
            let issues = try await store.recoverInterruptedOperations()
            attach(store, snapshot: await store.snapshot, to: collection)
            reportRecovery(issues, in: collection)
        } catch {
            collection.problem = error.localizedDescription
        }
    }

    private func attach(_ store: CollectionStore, snapshot: CollectionSnapshot, to collection: WorkspaceCollection) {
        collection.store = store
        collection.snapshot = snapshot
        collection.manifestID = snapshot.manifest.id
        collection.problem = nil
        startWatching(collection)
        reconcileEditors(in: collection)
    }

    private func reportRecovery(_ issues: [CollectionIssue], in collection: WorkspaceCollection) {
        guard !issues.isEmpty else { return }
        alertMessage = "An operation in “\(collection.name)” was interrupted and has been undone, except in these files, which changed outside Tavo afterwards and were left as they are:\n"
            + issues.map { "• \($0.path)" }.joined(separator: "\n")
    }

    /// One spelling per folder, so the same collection is recognised whether it was reached through a
    /// symlink, `/var` vs `/private/var`, or a resolved bookmark.
    static func canonicalPath(of url: URL) -> String {
        (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) ?? url.standardizedFileURL.path
    }

    /// Writes local.json: workspace entries (including removed ones), environment choices, overrides
    /// and globals. Owner-only; the caller has already kept credentials out of it unless the user chose.
    func persistLocal() {
        guard !localStateUnreadable else { return }
        let state = LocalState(collections: collections.map(\.local) + removedCollections, globals: globals)
        do {
            try LocalStorage.write(state, named: LocalStorage.stateFileName, in: supportDirectory)
        } catch {
            alertMessage = "Tavo could not save its local settings: \(error.localizedDescription)"
        }
    }

    // MARK: Saving

    /// Saves a collection request in place, or asks for a destination when it is a scratch request.
    func save(_ editor: RequestEditor) async {
        guard case .request(let collectionID, _) = editor.item else {
            editor.isPresentingSaveSheet = true
            return
        }
        let snapshot = collection(collectionID)?.snapshot
        // A file deleted outside Tavo is written again in its folder, if that still exists.
        let folder = snapshot?.request(editor.draft.id)?.parent ?? editor.relativePath.flatMap { path in
            snapshot?.folders.first { $0.directoryPath == (path as NSString).deletingLastPathComponent }?.id
        }
        await commit(PendingSave(document: editor.draft, collection: collectionID, folder: folder), from: editor)
    }

    /// Commits a save. Returns the editor's sidebar item afterwards (it changes when a scratch request is saved).
    /// The file must still be the version the editor loaded; with `replacing`, whatever is on disk now is
    /// overwritten (the user chose Replace after a conflict).
    @discardableResult
    func commit(_ pending: PendingSave, from editor: RequestEditor, sensitiveValues: SensitiveValuesChoice = .refuse, replacing: Bool = false) async -> SidebarItem? {
        guard let collection = collection(pending.collection), let store = collection.store, let snapshot = collection.snapshot else {
            editor.savePrompt = .failed("The collection is not available.")
            return nil
        }
        var document = pending.document
        if sensitiveValues == .remove { document.http = document.http.removingSensitiveValues() }
        var base: Fingerprint?
        if case .request(_, let id) = editor.item, id == document.id {
            base = editor.base
            if replacing, let path = snapshot.request(document.id)?.relativePath ?? editor.relativePath {
                base = Fingerprint.ofFile(at: snapshot.root.appendingPathComponent(path))
            }
        }
        do {
            let entry = try await store.save(document, in: pending.folder, basedOn: base, allowingSensitiveValues: sensitiveValues == .include)
            collection.snapshot = await store.snapshot
            let oldItem = editor.item
            editor.didSave(entry, in: collection.id, submittedName: pending.draftName)
            if oldItem != editor.item {
                editors[oldItem] = nil
                scratchItems.removeAll { $0 == oldItem }
                editors[editor.item] = editor
                // Tabs follow the editor to its new item.
                for session in sessions {
                    for index in session.tabs.indices where session.tabs[index].item == oldItem {
                        session.tabs[index] = WindowSession.Tab(item: editor.item, isPreview: false)
                    }
                    if session.selection == oldItem { session.selection = editor.item }
                }
            }
            return editor.item
        } catch CollectionError.containsSensitiveValues(let names) {
            editor.savePrompt = .sensitive(names: names, pending: pending)
        } catch let error as CollectionError {
            if case .modifiedExternally = error {
                editor.savePrompt = .conflict(message: error.localizedDescription, pending: pending, canReplace: true)
            } else if case .missing = error {
                editor.savePrompt = .conflict(message: error.localizedDescription, pending: pending, canReplace: false)
            } else {
                editor.savePrompt = .failed(error.localizedDescription)
            }
        } catch {
            editor.savePrompt = .failed(error.localizedDescription)
        }
        return nil
    }

    /// After a conflict: leave the file on disk as it is and save the draft as a new request next to it.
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
}
