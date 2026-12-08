// Package workspace holds the app's state and rules that are not drawing: open collections, request
// editors, windows and tabs, variables, secrets and the session. It is what the Swift app's AppModel was,
// without a UI toolkit: the desktop layer binds it to the frontend, which only renders it.
//
// One mutex guards the state. Methods are safe to call from any goroutine; after a change they call
// Options.Changed without holding it.
package workspace

import (
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// Options are the workspace's boundaries with the system.
type Options struct {
	// SupportDirectory is Tavo's private local directory (local.json, session.json, the journal).
	SupportDirectory string
	Secrets          secrets.Store
	// Trash moves a file or directory to the system trash.
	Trash func(path string) error
	// Watch calls changed after something changes inside root, or root itself is moved or removed, until
	// stop is called. Nil: collections are not watched.
	Watch func(root string, changed func()) (stop func(), err error)
	// Changed is called after the state changes.
	Changed func()
}

// Collection is a collection directory listed in the sidebar.
type Collection struct {
	// ID is this computer's identity for the collection, kept in local.json. Secret values, local overrides
	// and open tabs are keyed by it, so a copy of the same collection never shares them by accident.
	ID         model.ID
	ManifestID *model.ID
	// Path is the canonical path where it was last found.
	Path string
	// Snapshot is nil while the collection can't be read; Problem then says why.
	Snapshot *storage.Snapshot
	Problem  string
	// ActiveEnvironment is shared by all windows; each Send captures the one in effect.
	ActiveEnvironment *model.ID
	// Overrides are this computer's values for shared literal variables, keyed by binding id.
	Overrides map[string]string

	bookmark, fileID string
	store            *storage.Store
	stop             func()
}

func newCollection(local storage.LocalCollection) *Collection {
	overrides := local.Overrides
	if overrides == nil {
		overrides = map[string]string{}
	}
	return &Collection{ID: local.ID, ManifestID: local.ManifestID, Path: local.Path, ActiveEnvironment: local.ActiveEnvironment,
		Overrides: overrides, bookmark: local.Bookmark, fileID: local.FileID}
}

func (c *Collection) local() storage.LocalCollection {
	return storage.LocalCollection{ID: c.ID, ManifestID: c.ManifestID, Bookmark: c.bookmark, FileID: c.fileID, Path: c.Path,
		ActiveEnvironment: c.ActiveEnvironment, Overrides: c.Overrides, InSidebar: true}
}

// Name is the collection's name, or its folder's while it can't be read.
func (c *Collection) Name() string {
	if c.Snapshot != nil {
		return c.Snapshot.Manifest.Name
	}
	return filepath.Base(c.Path)
}

func (c *Collection) overrideValues() map[model.ID]string { return c.local().OverrideValues() }

// activeEnvironment is the selected environment, if it still exists.
func (c *Collection) activeEnvironment() (storage.EnvironmentEntry, bool) {
	if c == nil || c.ActiveEnvironment == nil || c.Snapshot == nil {
		return storage.EnvironmentEntry{}, false
	}
	return c.Snapshot.Environment(*c.ActiveEnvironment)
}

func (c *Collection) stopWatching() {
	if c.stop != nil {
		c.stop()
		c.stop = nil
	}
}

// CollectionPrompt asks what a folder holding an already known collection is.
type CollectionPrompt struct {
	Path     string   `json:"path"`
	Existing model.ID `json:"existing"`
	// CanRelink: the known entry's folder can't be found, so the opened folder is probably it, moved.
	CanRelink bool `json:"canRelink"`
}

// The answers to a CollectionPrompt; empty asks.
const (
	// Relink uses the known entry's identity (secret values, overrides, tabs) for the folder at its new place.
	Relink = "relink"
	// Separate treats the folder as a copy with its own identity.
	Separate = "separate"
)

// Workspace is the state shared by all windows.
type Workspace struct {
	options  Options
	executor transport.Executor

	mu          sync.Mutex
	collections []*Collection
	// scratch are the scratch requests, in the order they were made.
	scratch []Item
	editors map[Item]*Editor
	windows []*Window
	globals []model.VariableBinding

	alert            string
	collectionPrompt *CollectionPrompt
	variablePrompt   *VariablePrompt

	// secretPresence caches whether accounts have a value; cleared when Tavo changes one.
	secretPresence map[string]presence
	removed        []storage.LocalCollection
	pendingWindows []sessionWindow

	restored, terminating bool
	// localUnreadable: local.json exists but could not be read, so it is never overwritten.
	localUnreadable bool

	autosave    *time.Timer
	lastSession []byte

	// imports and exports are the previews of open sheets, by the key the sheet chose.
	imports map[string]*importSession
	exports map[string]*exportSession
}

// New returns an empty workspace; Restore fills it from the last launch.
func New(options Options) *Workspace {
	return &Workspace{options: options, executor: transport.NewExecutor(), editors: map[Item]*Editor{}, secretPresence: map[string]presence{},
		imports: map[string]*importSession{}, exports: map[string]*exportSession{}}
}

// Restore reads local.json and the session, and opens the collections. Nothing is sent.
func (w *Workspace) Restore() {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	w.restoreWorkspace()
	w.restoreSession()
}

// Close stops watching and saving. WriteSession first, to keep the session.
func (w *Workspace) Close() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.terminating = true
	if w.autosave != nil {
		w.autosave.Stop()
	}
	for _, c := range w.collections {
		c.stopWatching()
	}
	for _, e := range w.editors {
		e.stop()
	}
}

// changed tells the frontend and schedules the session save. Call it without holding the mutex.
func (w *Workspace) changed() {
	w.scheduleAutosave()
	if w.options.Changed != nil {
		w.options.Changed()
	}
}

func (w *Workspace) journalDirectory() string {
	return storage.JournalDirectory(w.options.SupportDirectory)
}

func (w *Workspace) open(path string) (*storage.Store, []storage.Issue, error) {
	store, err := storage.Open(path, storage.Options{JournalDirectory: w.journalDirectory(), Trash: w.options.Trash})
	if err != nil {
		return nil, nil, err
	}
	issues, err := store.RecoverInterruptedOperations()
	if err != nil {
		return nil, nil, err
	}
	return store, issues, nil
}

func (w *Workspace) collection(id model.ID) *Collection {
	for _, c := range w.collections {
		if c.ID == id {
			return c
		}
	}
	return nil
}

// restoreWorkspace reads local.json and opens the collections it lists.
func (w *Workspace) restoreWorkspace() {
	var state storage.LocalState
	if _, err := storage.ReadLocalFile(w.options.SupportDirectory, storage.StateFileName, &state); err != nil {
		state = storage.LocalState{}
		w.localUnreadable = true
		w.alert = "Tavo's local settings could not be read, so collections, global variables and environment choices from before are not shown. The file is left untouched: " +
			filepath.Join(w.options.SupportDirectory, storage.StateFileName) + ". " + err.Error()
	}
	w.globals = state.Globals
	for _, local := range state.Collections {
		if !local.InSidebar {
			w.removed = append(w.removed, local)
			continue
		}
		c := newCollection(local)
		w.collections = append(w.collections, c)
		if _, err := os.Stat(filepath.Join(c.Path, "collection.json")); errors.Is(err, os.ErrNotExist) {
			if moved := findRenamed(c.Path, c.fileID); moved != "" {
				c.Path = moved
			}
		}
		w.load(c)
	}
	w.persistLocal()
}

// findRenamed looks beside path for the folder with the identity fileID.
func findRenamed(path, fileID string) string {
	if fileID == "" {
		return ""
	}
	parent := filepath.Dir(path)
	entries, err := os.ReadDir(parent)
	if err != nil {
		return ""
	}
	for _, entry := range entries {
		candidate := filepath.Join(parent, entry.Name())
		if entry.IsDir() && storage.FileID(candidate) == fileID {
			if _, err := os.Stat(filepath.Join(candidate, "collection.json")); err == nil {
				return candidate
			}
		}
	}
	return ""
}

func (w *Workspace) load(c *Collection) {
	store, issues, err := w.open(c.Path)
	if err != nil {
		c.Problem = err.Error()
		if _, statErr := os.Stat(c.Path); errors.Is(statErr, os.ErrNotExist) {
			c.Problem = "The folder was moved or deleted, or its volume is not available."
		}
		return
	}
	w.attach(c, store)
	w.reportRecovery(issues, c)
}

func (w *Workspace) attach(c *Collection, store *storage.Store) {
	snapshot := store.Snapshot()
	c.store, c.Snapshot, c.Problem = store, &snapshot, ""
	c.Path = snapshot.Root
	c.fileID = storage.FileID(snapshot.Root)
	id := snapshot.Manifest.ID
	c.ManifestID = &id
	w.startWatching(c)
	w.reconcileEditors(c)
}

func (w *Workspace) reportRecovery(issues []storage.Issue, c *Collection) {
	if len(issues) == 0 {
		return
	}
	lines := make([]string, len(issues))
	for i, issue := range issues {
		lines[i] = "• " + issue.Path
	}
	w.alert = "An operation in “" + c.Name() + "” was interrupted and has been undone, except in these files, which changed outside Tavo afterwards and were left as they are:\n" + strings.Join(lines, "\n")
}

// canonicalPath is one spelling per folder, so a collection is recognised whether it was reached through a
// symbolic link or not.
func canonicalPath(path string) string {
	if absolute, err := filepath.Abs(path); err == nil {
		path = absolute
	}
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	return filepath.Clean(path)
}

// AddCollection adds an existing collection directory to the sidebar and returns its local id. If this
// computer already lists a collection with the same id, identity says whether the folder is that one moved
// (Relink) or a copy (Separate); without it a CollectionPrompt is raised and nothing is added.
func (w *Workspace) AddCollection(path, identity string) (model.ID, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.addCollection(path, identity)
	if c == nil {
		return model.ID{}, false
	}
	return c.ID, true
}

func (w *Workspace) addCollection(path, identity string) *Collection {
	path = canonicalPath(path)
	w.collectionPrompt = nil
	for _, c := range w.collections {
		if c.Path == path {
			if c.Snapshot == nil {
				w.load(c)
				w.persistLocal()
			}
			return c
		}
	}
	store, issues, err := w.open(path)
	if err != nil {
		w.alert = err.Error()
		return nil
	}
	snapshot := store.Snapshot()
	manifestID := snapshot.Manifest.ID
	local := storage.LocalCollection{ID: model.NewID(), Path: snapshot.Root, InSidebar: true}
	if known := slices.IndexFunc(w.collections, func(c *Collection) bool { return c.ManifestID != nil && *c.ManifestID == manifestID }); known >= 0 {
		existing := w.collections[known]
		switch identity {
		case Relink:
			existing.Path = snapshot.Root
			w.attach(existing, store)
			w.reportRecovery(issues, existing)
			w.persistLocal()
			return existing
		case Separate:
		default:
			w.collectionPrompt = &CollectionPrompt{Path: snapshot.Root, Existing: existing.ID, CanRelink: existing.Snapshot == nil}
			return nil
		}
	} else if i := lastIndexFunc(w.removed, func(l storage.LocalCollection) bool { return l.ManifestID != nil && *l.ManifestID == manifestID }); i >= 0 {
		// Added again: it keeps its secret values, overrides and environment.
		local = w.removed[i]
		w.removed = slices.Delete(w.removed, i, i+1)
		local.Path, local.InSidebar = snapshot.Root, true
	}
	c := newCollection(local)
	w.collections = append(w.collections, c)
	w.attach(c, store)
	w.reportRecovery(issues, c)
	w.persistLocal()
	return c
}

func lastIndexFunc[T any](list []T, match func(T) bool) int {
	for i := len(list) - 1; i >= 0; i-- {
		if match(list[i]) {
			return i
		}
	}
	return -1
}

// CreateCollection makes a new collection directory at path and adds it.
func (w *Workspace) CreateCollection(path string) (model.ID, error) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if _, err := storage.Create(path, filepath.Base(path), model.NewID(), storage.Options{}); err != nil {
		w.alert = err.Error()
		return model.ID{}, err
	}
	c := w.addCollection(path, "")
	if c == nil {
		detail := w.alert
		w.alert = ""
		if detail == "" {
			detail = "It could not be opened."
		}
		return model.ID{}, errors.New("The collection was created at " + path + ", but could not be opened: " + detail)
	}
	return c.ID, nil
}

// HasUnsavedChangesIn reports whether a request of the collection has unsaved edits.
func (w *Workspace) HasUnsavedChangesIn(id model.ID) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	for item, editor := range w.editors {
		if item.Collection == id && editor.hasUnsavedChanges() {
			return true
		}
	}
	return false
}

// HasUnsavedChanges reports whether any open request has unsaved edits.
func (w *Workspace) HasUnsavedChanges() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, editor := range w.editors {
		if editor.hasUnsavedChanges() {
			return true
		}
	}
	return false
}

// RemoveCollection takes the collection out of the sidebar (the folder is untouched) and closes its
// editors and tabs. Its local identity is remembered, so adding it again finds its secret values.
func (w *Workspace) RemoveCollection(id model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(id)
	if c == nil {
		return
	}
	w.collections = slices.DeleteFunc(w.collections, func(other *Collection) bool { return other == c })
	c.stopWatching()
	local := c.local()
	local.InSidebar = false
	w.removed = append(w.removed, local)
	for item := range w.editors {
		if item.Collection == id {
			w.discardEditor(item)
		}
	}
	belongs := func(item Item) bool { return item.Collection == id }
	for _, window := range w.windows {
		window.Tabs = slices.DeleteFunc(window.Tabs, func(t Tab) bool { return belongs(t.Item) })
		window.closed = slices.DeleteFunc(window.closed, belongs)
		if window.Selection != nil && window.tab(*window.Selection) < 0 {
			window.Selection = window.lastItem()
		}
	}
	for _, editor := range w.editors {
		if editor.VariableCollection != nil && *editor.VariableCollection == id {
			editor.VariableCollection = nil
		}
	}
	w.persistLocal()
}

// persistLocal writes local.json: workspace entries (including removed ones), environment choices,
// overrides and globals. Owner-only; credentials are kept out of it unless the user chose.
func (w *Workspace) persistLocal() {
	if w.localUnreadable {
		return
	}
	state := storage.LocalState{Globals: w.globals}
	for _, c := range w.collections {
		state.Collections = append(state.Collections, c.local())
	}
	state.Collections = append(state.Collections, w.removed...)
	if err := storage.WriteLocalFile(w.options.SupportDirectory, storage.StateFileName, state.Object()); err != nil {
		w.alert = "Tavo could not save its local settings: " + err.Error()
	}
}

// DismissAlert and DismissCollectionPrompt answer a notice or question by closing it.
func (w *Workspace) DismissAlert() {
	w.mu.Lock()
	w.alert = ""
	w.mu.Unlock()
	w.changed()
}

func (w *Workspace) DismissCollectionPrompt() {
	w.mu.Lock()
	w.collectionPrompt = nil
	w.mu.Unlock()
	w.changed()
}

// Alert raises a notice from outside the workspace (a dialog or clipboard problem).
func (w *Workspace) Alert(message string) {
	w.mu.Lock()
	w.alert = message
	w.mu.Unlock()
	w.changed()
}

// CollectionNameError says why name can't be a new collection's folder name, or "".
func CollectionNameError(name string) string {
	name = strings.TrimSpace(name)
	switch {
	case name == "":
		return "Enter a collection name."
	case name == "." || name == ".." || strings.ContainsAny(name, "/:") || strings.ContainsRune(name, filepath.Separator) ||
		strings.ContainsFunc(name, func(r rune) bool { return r < 0x20 || r >= 0x7f && r <= 0x9f }):
		return "Use a name without /, : or control characters."
	}
	return ""
}

// PrepareDefaultLocation creates Tavo's folder for new collections inside the Documents folder, keeping
// whatever it already holds.
func PrepareDefaultLocation(documents string) (string, error) {
	parent := filepath.Join(documents, "Tavo", "Collections")
	return parent, os.MkdirAll(parent, 0o755)
}
