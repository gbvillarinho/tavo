import Foundation
import TavoKit

/// Organizing a collection from the sidebar. Multi-file changes go through the store's journal;
/// deletion moves items to the Trash.
extension AppModel {
    /// Creates a saved, editable request directly in the selected collection or folder.
    @discardableResult
    func createRequest(in parent: UUID?, of collection: WorkspaceCollection, session: WindowSession) async -> SidebarItem? {
        let document = RequestDocument(name: "Untitled Request", http: HTTPRequest())
        guard let entry: RequestEntry = await perform(in: collection, { try await $0.save(document, in: parent) }) else { return nil }
        let item = SidebarItem.request(collection: collection.id, request: entry.id)
        guard self.collection(collection.id) === collection else { return nil }
        open(item, in: session, preview: false)
        return item
    }

    @discardableResult
    func createFolder(named name: String, in parent: UUID?, of collection: WorkspaceCollection) async -> UUID? {
        await perform(in: collection) { try await $0.createFolder(named: name, in: parent).id }
    }

    func renameRequest(_ id: UUID, to name: String, in collection: WorkspaceCollection) async {
        guard let entry = collection.snapshot?.request(id) else { return }
        let editor = editors[.request(collection: collection.id, request: id)]
        // The saved version is renamed; an open draft keeps its other edits.
        var document = editor?.saved ?? entry.document
        document.name = name
        let saved: RequestEntry? = await perform(in: collection) {
            try await $0.save(document, basedOn: editor?.base ?? entry.fingerprint, allowingSensitiveValues: true)
        }
        if let saved { editor?.rebase(on: saved) }
    }

    func renameFolder(_ id: UUID, to name: String, in collection: WorkspaceCollection) async {
        await perform(in: collection) { try await $0.renameFolder(id, to: name) }
    }

    func renameCollection(_ collection: WorkspaceCollection, to name: String) async {
        guard let snapshot = collection.snapshot else { return }
        var manifest = snapshot.manifest
        manifest.name = name
        await perform(in: collection) { try await $0.saveManifest(manifest, basedOn: snapshot.manifestFingerprint, allowingSensitiveValues: true) }
    }

    func duplicate(_ id: UUID, in collection: WorkspaceCollection) async {
        if collection.snapshot?.request(id) != nil {
            await perform(in: collection) { try await $0.duplicateRequest(id) }
        } else {
            await perform(in: collection) { try await $0.duplicateFolder(id) }
        }
    }

    /// Moves a request or folder to position `index` under `parent` (`nil`: the collection's top level).
    /// Open tabs stay open: ids don't change.
    func move(_ id: UUID, to parent: UUID?, at index: Int, in collection: WorkspaceCollection) async {
        await perform(in: collection) { try await $0.move(id, to: parent, at: index) }
    }

    /// Requests affected by deleting an item (itself, or everything in a folder).
    func requestIDs(in id: UUID, of collection: WorkspaceCollection) -> [UUID] {
        guard let snapshot = collection.snapshot else { return [] }
        if snapshot.request(id) != nil { return [id] }
        let folders = snapshot.folderAndDescendants(id)
        return snapshot.requests.filter { $0.parent.map(folders.contains) ?? false }.map(\.id)
    }

    /// Moves an item to the Trash, then closes its tabs (the caller has warned about unsaved changes)
    /// and cancels its requests in flight. Returns where it went in the Trash.
    @discardableResult
    func delete(_ id: UUID, in collection: WorkspaceCollection) async -> URL? {
        let affected = requestIDs(in: id, of: collection)
        guard let trashed = await perform(in: collection, { try await $0.trash(id) }) else { return nil }
        for requestID in affected {
            let item = SidebarItem.request(collection: collection.id, request: requestID)
            for session in sessions where session.tabs.contains(where: { $0.item == item }) {
                close(item, in: session, discarding: true)
            }
            discardEditor(item)
        }
        return trashed
    }

    /// Runs a store operation, then brings the sidebar and open editors up to date.
    @discardableResult
    private func perform<T>(in collection: WorkspaceCollection, _ operation: (CollectionStore) async throws -> T) async -> T? {
        guard let store = collection.store else { return nil }
        do {
            let result = try await operation(store)
            collection.snapshot = await store.snapshot
            reconcileEditors(in: collection)
            return result
        } catch {
            collection.snapshot = await store.snapshot
            alertMessage = error.localizedDescription
            return nil
        }
    }
}
