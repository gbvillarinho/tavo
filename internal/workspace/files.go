package workspace

import (
	"slices"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// Keeping open collections in step with their folders (changes made by other editors, Git or the file
// manager), and organizing them from the sidebar.

func (w *Workspace) startWatching(c *Collection) {
	c.stopWatching()
	if w.options.Watch == nil {
		return
	}
	id := c.ID
	// A collection that can't be watched still works; it is rescanned when Tavo changes it.
	if stop, err := w.options.Watch(c.Path, func() { w.Refresh(id) }); err == nil {
		c.stop = stop
	}
}

// Refresh rescans a collection and brings its editors up to date. Tavo's own writes match the
// fingerprints it recorded, so they change nothing.
func (w *Workspace) Refresh(collection model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if c := w.collection(collection); c != nil {
		w.refresh(c)
	}
}

func (w *Workspace) refresh(c *Collection) {
	if c.store == nil {
		return
	}
	snapshot, err := c.store.Reload()
	if err == nil {
		c.Snapshot, c.Problem = &snapshot, ""
		w.reconcileEditors(c)
		return
	}
	// The folder itself was renamed: follow it.
	if moved := findRenamed(c.Path, c.fileID); moved != "" && moved != c.Path {
		if store, _, openErr := w.open(moved); openErr == nil {
			w.attach(c, store)
			w.persistLocal()
			return
		}
	}
	c.Snapshot, c.Problem = nil, err.Error()
	w.reconcileEditors(c)
}

// reconcileEditors compares each open editor of the collection with its file:
//   - unchanged: nothing to do;
//   - changed and the editor has no unsaved changes: the editor takes the new version;
//   - only its name or position changed: taken, the draft is kept;
//   - otherwise: the editor shows the conflict and the file is never overwritten without Replace.
func (w *Workspace) reconcileEditors(c *Collection) {
	for item, e := range w.editors {
		if item.Collection != c.ID {
			continue
		}
		if c.Snapshot == nil {
			reason := c.Problem
			if reason == "" {
				reason = "The collection is not available."
			}
			e.File = FileState{FileUnreadable, reason}
			continue
		}
		if entry, ok := c.Snapshot.Request(item.Request); ok {
			switch {
			case entry.Fingerprint == e.base:
				if e.Saved == nil || e.File.Kind != FileCurrent {
					e.rebase(entry)
				} else {
					e.relativePath = entry.RelativePath
				}
			case e.Saved != nil && !e.hasUnsavedChanges():
				e.adopt(entry)
			case e.differsOnlyInPlacement(entry):
				e.rebase(entry)
			case e.File.Kind != FileChanged:
				e.File, e.KeepsMine = FileState{Kind: FileChanged}, false
			}
			continue
		}
		e.File = FileState{Kind: FileDeleted}
		if i := slices.IndexFunc(c.Snapshot.Issues, func(issue storage.Issue) bool { return e.relativePath != "" && issue.Path == e.relativePath }); i >= 0 {
			e.File = FileState{FileUnreadable, c.Snapshot.Issues[i].Message}
		}
	}
}

// ReloadFromDisk is the conflict banner's choice: discard the draft and take the file on disk.
func (w *Workspace) ReloadFromDisk(item Item) {
	w.edit(item, func(e *Editor) {
		if c := w.collection(item.Collection); c != nil && c.Snapshot != nil {
			if entry, ok := c.Snapshot.Request(item.Request); ok {
				e.adopt(entry)
			}
		}
	})
}

// perform runs a store operation, then brings the sidebar and open editors up to date. The mutex is held.
func (w *Workspace) perform(c *Collection, operation func(*storage.Store) error) bool {
	if c == nil || c.store == nil {
		return false
	}
	err := operation(c.store)
	w.refreshSnapshot(c)
	if err != nil {
		w.alert = err.Error()
		return false
	}
	w.reconcileEditors(c)
	return true
}

// organize runs perform on a collection by id.
func (w *Workspace) organize(collection model.ID, operation func(*storage.Store) error) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.perform(w.collection(collection), operation)
}

// CreateRequest creates a saved, editable request directly in the collection or folder, and opens it.
func (w *Workspace) CreateRequest(window, collection model.ID, parent *model.ID) (Item, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	var entry storage.RequestEntry
	created := w.perform(w.collection(collection), func(store *storage.Store) (err error) {
		entry, err = store.SaveRequest(newDocument(), storage.SaveOptions{In: parent})
		return err
	})
	if !created {
		return Item{}, false
	}
	item := Item{Collection: collection, Request: entry.Document.ID}
	if s := w.window(window); s != nil {
		w.openIn(s, item, false)
	}
	return item, true
}

func (w *Workspace) CreateFolder(collection model.ID, name string, parent *model.ID) (model.ID, bool) {
	var folder storage.FolderEntry
	created := w.organize(collection, func(store *storage.Store) (err error) {
		folder, err = store.CreateFolder(name, parent)
		return err
	})
	if !created {
		return model.ID{}, false
	}
	return folder.ID(), true
}

// RenameRequest renames the saved version; an open draft keeps its other edits.
func (w *Workspace) RenameRequest(collection, request model.ID, name string) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	if c == nil || c.Snapshot == nil {
		return
	}
	entry, ok := c.Snapshot.Request(request)
	if !ok {
		return
	}
	e := w.editors[Item{Collection: collection, Request: request}]
	document, base := entry.Document, entry.Fingerprint
	if e != nil {
		if e.Saved != nil {
			document = *e.Saved
		}
		if e.base != "" {
			base = e.base
		}
	}
	document.Name = name
	var saved storage.RequestEntry
	renamed := w.perform(c, func(store *storage.Store) (err error) {
		saved, err = store.SaveRequest(document, storage.SaveOptions{BasedOn: base, AllowSensitiveValues: true})
		return err
	})
	if renamed && e != nil {
		e.rebase(saved)
	}
}

func (w *Workspace) RenameFolder(collection, folder model.ID, name string) {
	w.organize(collection, func(store *storage.Store) error { return store.RenameFolder(folder, name) })
}

func (w *Workspace) RenameCollection(collection model.ID, name string) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	if c == nil || c.Snapshot == nil {
		return
	}
	manifest, base := c.Snapshot.Manifest, c.Snapshot.ManifestFingerprint
	manifest.Name = name
	w.perform(c, func(store *storage.Store) error {
		_, err := store.SaveManifest(manifest, storage.SaveOptions{BasedOn: base, AllowSensitiveValues: true})
		return err
	})
}

// Duplicate copies a request or a folder.
func (w *Workspace) Duplicate(collection, id model.ID) {
	w.organize(collection, func(store *storage.Store) error {
		var err error
		if _, ok := store.Snapshot().Request(id); ok {
			_, err = store.DuplicateRequest(id)
		} else {
			_, err = store.DuplicateFolder(id)
		}
		return err
	})
}

// Move puts a request or folder at position index under parent (nil: the collection's top level). Open
// tabs stay open: ids don't change.
func (w *Workspace) Move(collection, id model.ID, parent *model.ID, index int) {
	w.organize(collection, func(store *storage.Store) error { return store.Move(id, parent, index) })
}

// requestsIn are the requests affected by deleting an item: itself, or everything in a folder.
func requestsIn(c *Collection, id model.ID) []model.ID {
	if c == nil || c.Snapshot == nil {
		return nil
	}
	if _, ok := c.Snapshot.Request(id); ok {
		return []model.ID{id}
	}
	folders := c.Snapshot.FolderAndDescendants(id)
	var requests []model.ID
	for _, r := range c.Snapshot.Requests {
		if r.Parent != nil && folders[*r.Parent] {
			requests = append(requests, r.Document.ID)
		}
	}
	return requests
}

// UnsavedIn counts the requests deleting an item would affect that have unsaved changes.
func (w *Workspace) UnsavedIn(collection, id model.ID) int {
	w.mu.Lock()
	defer w.mu.Unlock()
	count := 0
	for _, request := range requestsIn(w.collection(collection), id) {
		if e := w.editors[Item{Collection: collection, Request: request}]; e != nil && e.hasUnsavedChanges() {
			count++
		}
	}
	return count
}

// Delete moves an item to the Trash, then closes its tabs (the caller has warned about unsaved changes)
// and cancels its requests in flight.
func (w *Workspace) Delete(collection, id model.ID) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	affected := requestsIn(c, id)
	if !w.perform(c, func(store *storage.Store) error { return store.Trash(id) }) {
		return false
	}
	for _, request := range affected {
		item := Item{Collection: collection, Request: request}
		for _, s := range w.windows {
			w.closeIn(s, item, true)
		}
		w.discardEditor(item)
	}
	return true
}
