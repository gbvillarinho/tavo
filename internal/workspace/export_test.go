package workspace

import "github.com/gbvillarinho/tavo/internal/model"

// DraftForTest lets the tests in workspace_test, which use the real watcher, see a draft.
func (w *Workspace) DraftForTest(item Item) (name string, unsaved bool) {
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	return e.Draft.Name, e.hasUnsavedChanges()
}

// RequestForTest finds a collection's first request.
func (w *Workspace) RequestForTest(collection model.ID) (item Item, path string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	entry := w.collection(collection).Snapshot.Requests[0]
	return Item{Collection: collection, Request: entry.Document.ID}, entry.RelativePath
}
