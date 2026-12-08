package workspace

import (
	"errors"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
)

// PendingSave is a save waiting for the user: what to write and where.
type PendingSave struct {
	Document   model.RequestDocument `json:"document"`
	Collection model.ID              `json:"collection"`
	Folder     *model.ID             `json:"folder,omitempty"`
	// DraftName is the editor's name when the save was requested. If the draft is renamed before the save
	// completes, that newer name is kept. It differs from Document.Name for "save as copy".
	DraftName string `json:"draftName"`
}

// The kinds of SavePrompt.
const (
	// SaveSensitive: credential-like values were refused; Pending is retried with the user's choice.
	SaveSensitive = "sensitive"
	// SaveConflict: the file changed (or disappeared) since this editor loaded it.
	SaveConflict = "conflict"
	SaveFailed   = "failed"
)

type SavePrompt struct {
	Kind    string      `json:"kind"`
	Names   []string    `json:"names,omitempty"`
	Message string      `json:"message,omitempty"`
	Pending PendingSave `json:"pending"`
	// CanReplace: the conflicting file still exists.
	CanReplace bool `json:"canReplace,omitempty"`
}

// What to do with credential-like values in a request being saved.
const (
	// RefuseSensitive asks the user.
	RefuseSensitive  = ""
	RemoveSensitive  = "remove"
	IncludeSensitive = "include"
)

// CommitOptions qualify a commit.
type CommitOptions struct {
	Sensitive string `json:"sensitive,omitempty"`
	// Replacing overwrites whatever is on disk now: the user chose Replace after a conflict.
	Replacing bool `json:"replacing,omitempty"`
}

// Save saves a collection request in place, or asks for a destination when it is a scratch request.
func (w *Workspace) Save(item Item) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return
	}
	if item.Scratch() {
		e.SaveSheet = true
		return
	}
	var folder *model.ID
	if c := w.collection(item.Collection); c != nil && c.Snapshot != nil {
		if entry, ok := c.Snapshot.Request(e.Draft.ID); ok {
			folder = entry.Parent
		} else if e.relativePath != "" {
			// A file deleted outside Tavo is written again in its folder, if that still exists.
			for _, f := range c.Snapshot.Folders {
				if f.DirectoryPath() == path.Dir(e.relativePath) {
					id := f.ID()
					folder = &id
				}
			}
		}
	}
	w.commit(e, PendingSave{Document: e.Draft, Collection: item.Collection, Folder: folder, DraftName: e.Draft.Name}, CommitOptions{})
}

// Commit writes a pending save and returns the editor's item afterwards (it changes when a scratch
// request is saved); false when the save was refused, with the editor's SavePrompt saying why.
func (w *Workspace) Commit(item Item, pending PendingSave, options CommitOptions) (Item, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return Item{}, false
	}
	return w.commit(e, pending, options)
}

// commit writes the file only if it is still the version the editor loaded, unless replacing.
func (w *Workspace) commit(e *Editor, pending PendingSave, options CommitOptions) (Item, bool) {
	if pending.DraftName == "" {
		pending.DraftName = pending.Document.Name
	}
	e.SavePrompt = nil
	fail := func(message string) (Item, bool) {
		e.SavePrompt = &SavePrompt{Kind: SaveFailed, Message: message, Pending: pending}
		return Item{}, false
	}
	c := w.collection(pending.Collection)
	if c == nil || c.store == nil || c.Snapshot == nil {
		return fail("The collection is not available.")
	}
	document := pending.Document
	if options.Sensitive == RemoveSensitive {
		document.HTTP = document.HTTP.RemovingSensitiveValues()
	}
	var base storage.Fingerprint
	if !e.Item.Scratch() && e.Item.Request == document.ID {
		base = e.base
		if options.Replacing {
			relative := e.relativePath
			if entry, ok := c.Snapshot.Request(document.ID); ok {
				relative = entry.RelativePath
			}
			if data, err := os.ReadFile(filepath.Join(c.Snapshot.Root, filepath.FromSlash(relative))); err == nil && relative != "" {
				base = storage.FingerprintOf(data)
			}
		}
	}
	entry, err := c.store.SaveRequest(document, storage.SaveOptions{In: pending.Folder, BasedOn: base, AllowSensitiveValues: options.Sensitive == IncludeSensitive})
	if err != nil {
		if x, ok := errors.AsType[*storage.Error](err); ok {
			switch x.Kind {
			case storage.ContainsSensitiveValues:
				e.SavePrompt = &SavePrompt{Kind: SaveSensitive, Names: x.Names, Pending: pending}
				return Item{}, false
			case storage.ModifiedExternally, storage.Missing:
				e.SavePrompt = &SavePrompt{Kind: SaveConflict, Message: err.Error(), Pending: pending, CanReplace: x.Kind == storage.ModifiedExternally}
				return Item{}, false
			}
		}
		return fail(err.Error())
	}
	w.refreshSnapshot(c)
	old := e.Item
	e.didSave(entry, c.ID, pending.DraftName)
	if old != e.Item {
		delete(w.editors, old)
		w.scratch = slices.DeleteFunc(w.scratch, func(other Item) bool { return other == old })
		w.editors[e.Item] = e
		// Tabs follow the editor to its new item.
		for _, window := range w.windows {
			for i := range window.Tabs {
				if window.Tabs[i].Item == old {
					window.Tabs[i] = Tab{Item: e.Item}
				}
			}
			if window.Selection != nil && *window.Selection == old {
				selected := e.Item
				window.Selection = &selected
			}
		}
	}
	return e.Item, true
}

func (w *Workspace) refreshSnapshot(c *Collection) {
	snapshot := c.store.Snapshot()
	c.Snapshot = &snapshot
}

// SaveAsCopy leaves the file on disk as it is and saves the draft as a new request next to it.
func (w *Workspace) SaveAsCopy(item Item, pending PendingSave) (Item, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return Item{}, false
	}
	if pending.DraftName == "" {
		pending.DraftName = pending.Document.Name
	}
	pending.Document.ID = model.NewID()
	pending.Document.Name += " copy"
	return w.commit(e, pending, CommitOptions{})
}

// StoreCredentialsAsSecrets is "Store as Secret" from the save prompt: each credential typed into a header
// or query parameter becomes a secret collection variable (credential store first), the row refers to it,
// and the request is saved.
func (w *Workspace) StoreCredentialsAsSecrets(item Item, pending PendingSave) (Item, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return Item{}, false
	}
	c := w.collection(pending.Collection)
	if c == nil || c.Snapshot == nil {
		e.SavePrompt = &SavePrompt{Kind: SaveFailed, Message: "The collection is not available.", Pending: pending}
		return Item{}, false
	}
	taken := map[string]bool{}
	take := func(bindings []model.VariableBinding) {
		for _, b := range bindings {
			taken[b.Name] = true
		}
	}
	take(c.Snapshot.Manifest.Variables)
	take(w.globals)
	for _, environment := range c.Snapshot.Environments {
		take(environment.Document.Variables)
	}

	type replacement struct {
		query                 bool
		index                 int
		original, replacement string
	}
	var created []model.VariableBinding
	var replacements []replacement
	convert := func(rows []model.KeyValue, query bool) []model.KeyValue {
		rows = slices.Clone(rows)
		for i, row := range rows {
			if !model.IsSensitiveName(row.Name) || !model.HoldsLiteralCredential(row.Value) {
				continue
			}
			value, prefix := row.Value, ""
			// Keep an authorization scheme ("Bearer abc" → "Bearer {{authorization}}").
			if scheme, rest, ok := template.SplitScheme(row.Value); ok {
				value, prefix = rest, scheme+" "
			}
			name := template.VariableName(row.Name, taken)
			taken[name] = true
			created = append(created, model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true})
			rows[i].Value = prefix + "{{" + name + "}}"
			replacements = append(replacements, replacement{query, i, row.Value, rows[i].Value})
		}
		return rows
	}
	document := pending.Document
	document.HTTP.Headers = convert(document.HTTP.Headers, false)
	document.HTTP.Query = convert(document.HTTP.Query, true)
	ids := map[model.ID]bool{}
	for _, b := range created {
		ids[b.ID] = true
	}
	all := append(slices.Clone(c.Snapshot.Manifest.Variables), created...)
	if !w.storeInKeychain(ids, all, Scope{Kind: ScopeCollection}, c) {
		return Item{}, false
	}

	// The variables exist now: the draft refers to them even if saving the request fails, so a retry
	// doesn't create them again.
	draft := e.Draft.HTTP
	draft.Headers, draft.Query = slices.Clone(draft.Headers), slices.Clone(draft.Query)
	for _, r := range replacements {
		rows := draft.Headers
		if r.query {
			rows = draft.Query
		}
		if r.index < len(rows) && rows[r.index].Value == r.original {
			rows[r.index].Value = r.replacement
		}
	}
	e.Draft.HTTP = draft
	pending.Document = document
	return w.commit(e, pending, CommitOptions{})
}

// SaveTo saves a request under name in a collection and folder, as the destination sheet does.
func (w *Workspace) SaveTo(item Item, name string, collection model.ID, folder *model.ID) (Item, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return Item{}, false
	}
	e.SaveSheet = false
	e.Draft.Name = strings.TrimSpace(name)
	return w.commit(e, PendingSave{Document: e.Draft, Collection: collection, Folder: folder}, CommitOptions{})
}

// SaveMineAsCopy saves a draft that conflicts with its file as a new request in the same folder.
func (w *Workspace) SaveMineAsCopy(item Item) (Item, bool) {
	w.mu.Lock()
	e := w.editor(item)
	if e == nil || item.Scratch() {
		w.mu.Unlock()
		return Item{}, false
	}
	pending := PendingSave{Document: e.Draft, Collection: item.Collection}
	if c := w.collection(item.Collection); c != nil && c.Snapshot != nil {
		if entry, ok := c.Snapshot.Request(item.Request); ok {
			pending.Folder = entry.Parent
		}
	}
	w.mu.Unlock()
	return w.SaveAsCopy(item, pending)
}
