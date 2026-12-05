import Foundation
import TavoKit

/// Keeping open collections in step with their folders: changes made by other editors, Git or Finder.
extension AppModel {
    func startWatching(_ collection: WorkspaceCollection) {
        collection.stopWatching()
        guard let watcher = DirectoryWatcher(directory: URL(fileURLWithPath: collection.path)) else { return }
        collection.watcher = watcher
        collection.watchTask = Task { [weak self, weak collection] in
            for await _ in watcher.changes {
                // Let a burst of changes (a Git checkout) settle before rescanning.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, let collection else { return }
                await self.refresh(collection)
            }
        }
    }

    /// Rescans a collection and brings its editors up to date. Tavo's own writes match the fingerprints
    /// it recorded, so they change nothing.
    func refresh(_ collection: WorkspaceCollection) async {
        guard let store = collection.store else { return }
        do {
            collection.snapshot = try await store.reload()
            collection.problem = nil
        } catch {
            // The folder itself was moved: follow it if its bookmark still finds it.
            var stale = false
            if let url = try? URL(resolvingBookmarkData: collection.bookmark, options: [.withoutUI], bookmarkDataIsStale: &stale),
               Self.canonicalPath(of: url) != collection.path,
               FileManager.default.fileExists(atPath: url.appendingPathComponent(CollectionStore.manifestName).path) {
                collection.path = Self.canonicalPath(of: url)
                collection.bookmark = (try? url.bookmarkData()) ?? collection.bookmark
                if let moved = try? await CollectionStore.open(at: url, journalDirectory: journalDirectory) {
                    collection.store = moved
                    collection.snapshot = await moved.snapshot
                    collection.problem = nil
                    startWatching(collection)
                    persistLocal()
                }
            } else {
                collection.snapshot = nil
                collection.problem = error.localizedDescription
            }
        }
        reconcileEditors(in: collection)
    }

    /// Compares each open editor of the collection with its file:
    /// - unchanged: nothing to do;
    /// - changed and the editor has no unsaved changes: the editor takes the new version;
    /// - only its name or position changed: taken, the draft is kept;
    /// - otherwise: the editor shows the conflict and the file is never overwritten without Replace.
    func reconcileEditors(in collection: WorkspaceCollection) {
        for (item, editor) in editors {
            guard case .request(let collectionID, let requestID) = item, collectionID == collection.id else { continue }
            guard let snapshot = collection.snapshot else {
                editor.fileState = .unreadable(collection.problem ?? "The collection is not available.")
                continue
            }
            if let entry = snapshot.request(requestID) {
                if entry.fingerprint == editor.base {
                    if editor.saved == nil || editor.fileState != .current {
                        editor.rebase(on: entry)
                    } else {
                        editor.relativePath = entry.relativePath
                    }
                } else if editor.saved != nil, !editor.hasUnsavedChanges {
                    editor.adopt(entry)
                } else if editor.differsOnlyInPlacement(entry) {
                    editor.rebase(on: entry)
                } else if editor.fileState != .changedOnDisk {
                    editor.fileState = .changedOnDisk
                    editor.keepsMineOverDisk = false
                }
            } else if let path = editor.relativePath, let issue = snapshot.issues.first(where: { $0.path == path }) {
                editor.fileState = .unreadable(issue.message)
            } else {
                editor.fileState = .deleted
            }
        }
    }

    /// Conflict banner: discard the draft and take the file on disk.
    func reloadFromDisk(_ editor: RequestEditor) {
        guard case .request(let collectionID, let requestID) = editor.item,
              let entry = collection(collectionID)?.snapshot?.request(requestID) else { return }
        editor.adopt(entry)
    }
}
