package workspace

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"time"

	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// session.json is what is restored at the next launch: windows, tabs and unsaved drafts. It keeps the
// Swift app's layout, so either app reads the other's. Credential values typed into headers and query
// parameters are never written here.

const sessionFileName = "session.json"

// autosaveDelay is how long after a change the session is written.
const autosaveDelay = time.Second

type sessionWindow struct {
	ID        model.ID
	Tabs      []Tab
	Selection *Item
}

type credentialRow struct {
	Query bool `json:"isQuery"`
	Index int  `json:"index"`
}

type sessionDraft struct {
	Item     Item
	Document model.RequestDocument
	// Base is the file version the draft was based on.
	Base               storage.Fingerprint
	VariableCollection *model.ID
	// Dropped are credential values left out, as labels ("Authorization (header)").
	Dropped []string
	// FromFile are credential rows whose value was the one in the saved file; restored from the file.
	FromFile []credentialRow
}

type sessionFile struct {
	Windows []sessionWindow
	Drafts  []sessionDraft
}

// sidebarItem is how the Swift app encoded an Item.
type sidebarItem struct {
	Scratch *struct {
		ID model.ID `json:"_0"`
	} `json:"scratch,omitempty"`
	Request *struct {
		Collection model.ID `json:"collection"`
		Request    model.ID `json:"request"`
	} `json:"request,omitempty"`
}

func (s sidebarItem) item() Item {
	switch {
	case s.Scratch != nil:
		return Item{Request: s.Scratch.ID}
	case s.Request != nil:
		return Item{Collection: s.Request.Collection, Request: s.Request.Request}
	}
	return Item{}
}

func itemObject(item Item) jsonfile.Object {
	if item.Scratch() {
		return jsonfile.Object{"scratch": jsonfile.Object{"_0": item.Request}}
	}
	return jsonfile.Object{"request": jsonfile.Object{"collection": item.Collection, "request": item.Request}}
}

func (f sessionFile) object() jsonfile.Object {
	windows := make([]any, len(f.Windows))
	for i, s := range f.Windows {
		tabs := make([]any, len(s.Tabs))
		for j, tab := range s.Tabs {
			tabs[j] = jsonfile.Object{"item": itemObject(tab.Item), "isPreview": tab.Preview}
		}
		o := jsonfile.Object{"id": s.ID, "tabs": tabs}
		if s.Selection != nil {
			o["selection"] = itemObject(*s.Selection)
		}
		windows[i] = o
	}
	drafts := make([]any, len(f.Drafts))
	for i, d := range f.Drafts {
		dropped := make([]any, len(d.Dropped))
		for j, label := range d.Dropped {
			dropped[j] = label
		}
		fromFile := make([]any, len(d.FromFile))
		for j, row := range d.FromFile {
			fromFile[j] = jsonfile.Object{"isQuery": row.Query, "index": row.Index}
		}
		o := jsonfile.Object{"item": itemObject(d.Item), "document": model.RequestObject(d.Document), "droppedCredentials": dropped, "fromFile": fromFile}
		if d.Base != "" {
			o["base"] = jsonfile.Object{"digest": string(d.Base)}
		}
		if d.VariableCollection != nil {
			o["variableCollection"] = *d.VariableCollection
		}
		drafts[i] = o
	}
	return jsonfile.Object{"windows": windows, "drafts": drafts}
}

func (f *sessionFile) UnmarshalJSON(data []byte) error {
	var raw struct {
		Windows []struct {
			ID   model.ID `json:"id"`
			Tabs []struct {
				Item    sidebarItem `json:"item"`
				Preview bool        `json:"isPreview"`
			} `json:"tabs"`
			Selection *sidebarItem `json:"selection"`
		} `json:"windows"`
		Drafts []struct {
			Item     sidebarItem     `json:"item"`
			Document json.RawMessage `json:"document"`
			Base     *struct {
				Digest storage.Fingerprint `json:"digest"`
			} `json:"base"`
			VariableCollection *model.ID       `json:"variableCollection"`
			Dropped            []string        `json:"droppedCredentials"`
			FromFile           []credentialRow `json:"fromFile"`
		} `json:"drafts"`
	}
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	*f = sessionFile{}
	for _, s := range raw.Windows {
		window := sessionWindow{ID: s.ID}
		for _, tab := range s.Tabs {
			window.Tabs = append(window.Tabs, Tab{Item: tab.Item.item(), Preview: tab.Preview})
		}
		if s.Selection != nil {
			selected := s.Selection.item()
			window.Selection = &selected
		}
		f.Windows = append(f.Windows, window)
	}
	for _, d := range raw.Drafts {
		document, _, err := model.ReadRequest(d.Document)
		if err != nil {
			return fmt.Errorf("draft: %w", err)
		}
		draft := sessionDraft{Item: d.Item.item(), Document: document, VariableCollection: d.VariableCollection, Dropped: d.Dropped, FromFile: d.FromFile}
		if d.Base != nil {
			draft.Base = d.Base.Digest
		}
		f.Drafts = append(f.Drafts, draft)
	}
	return nil
}

// session is the session as it would be written now.
func (w *Workspace) session() sessionFile {
	var file sessionFile
	for _, s := range w.windows {
		file.Windows = append(file.Windows, sessionWindow{ID: s.ID, Tabs: s.Tabs, Selection: s.Selection})
	}
	// Windows of the last launch that no window has claimed yet are not lost.
	file.Windows = append(file.Windows, w.pendingWindows...)
	var requests []Item
	for item := range w.editors {
		if !item.Scratch() {
			requests = append(requests, item)
		}
	}
	slices.SortFunc(requests, Item.compare)
	for _, item := range append(slices.Clone(w.scratch), requests...) {
		if e := w.editors[item]; e != nil && (item.Scratch() || e.hasUnsavedChanges()) {
			file.Drafts = append(file.Drafts, draftOf(e))
		}
	}
	return file
}

func rowKind(query bool) string {
	if query {
		return "query parameter"
	}
	return "header"
}

// draftOf is a draft with literal credentials in headers and query parameters left out. Values identical
// to the saved file are recorded as such and read back from the file; the others are listed, so the
// restored request can say what was not kept. Bodies are not scanned.
func draftOf(e *Editor) sessionDraft {
	d := sessionDraft{Item: e.Item, Document: e.Draft, Base: e.base, VariableCollection: e.VariableCollection}
	strip := func(rows []model.KeyValue, saved []model.KeyValue, query bool) []model.KeyValue {
		rows = slices.Clone(rows)
		for i, row := range rows {
			if !model.IsSensitiveName(row.Name) || !model.HoldsLiteralCredential(row.Value) {
				continue
			}
			if i < len(saved) && saved[i].Name == row.Name && saved[i].Value == row.Value {
				d.FromFile = append(d.FromFile, credentialRow{query, i})
			} else {
				d.Dropped = append(d.Dropped, row.Name+" ("+rowKind(query)+")")
			}
			rows[i].Value = ""
		}
		return rows
	}
	var saved model.HTTPRequest
	if e.Saved != nil {
		saved = e.Saved.HTTP
	}
	d.Document.HTTP.Headers = strip(e.Draft.HTTP.Headers, saved.Headers, false)
	d.Document.HTTP.Query = strip(e.Draft.HTTP.Query, saved.Query, true)
	return d
}

// WriteSession writes the session now.
func (w *Workspace) WriteSession() error {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.writeSession()
}

func (w *Workspace) writeSession() error {
	object := w.session().object()
	data, err := jsonfile.Marshal(object)
	if err != nil {
		return err
	}
	if bytes.Equal(data, w.lastSession) {
		return nil
	}
	if err := storage.WriteLocalFile(w.options.SupportDirectory, sessionFileName, object); err != nil {
		return err
	}
	w.lastSession = data
	return nil
}

// CredentialsLostOnQuit lists the credential values that quitting now would not keep, with the request
// each is in.
func (w *Workspace) CredentialsLostOnQuit() []string {
	w.mu.Lock()
	defer w.mu.Unlock()
	var lost []string
	for _, d := range w.session().Drafts {
		for _, label := range d.Dropped {
			lost = append(lost, label+" in “"+d.Document.Name+"”")
		}
	}
	return lost
}

// scheduleAutosave writes the session about a second after something changed.
func (w *Workspace) scheduleAutosave() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.restored || w.terminating || w.autosave != nil {
		return
	}
	w.autosave = time.AfterFunc(autosaveDelay, func() {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.autosave = nil
		if !w.terminating {
			// Quitting writes it again and reports a failure then.
			_ = w.writeSession()
		}
	})
}

// restoreSession recreates drafts and remembers the last windows, after the workspace is open. Nothing is
// sent.
func (w *Workspace) restoreSession() {
	w.restored = true
	var file sessionFile
	found, err := storage.ReadLocalFile(w.options.SupportDirectory, sessionFileName, &file)
	if err != nil {
		// Set it aside, so that saving this session doesn't destroy what it holds.
		path := filepath.Join(w.options.SupportDirectory, sessionFileName)
		aside := path + ".unreadable-" + strconv.FormatInt(time.Now().Unix(), 10)
		w.alert = "The last session could not be restored: " + err.Error()
		if os.Rename(path, aside) == nil {
			w.alert += " The file was kept as " + aside + "."
		}
		return
	}
	if !found {
		return
	}
	for _, draft := range file.Drafts {
		w.restore(draft)
	}
	w.pendingWindows = file.Windows
}

func (w *Workspace) restore(draft sessionDraft) {
	document, dropped := draft.Document, draft.Dropped
	if draft.Item.Scratch() {
		e := newEditor(draft.Item, document)
		e.VariableCollection, e.DroppedCredentials = draft.VariableCollection, dropped
		w.editors[draft.Item] = e
		w.scratch = append(w.scratch, draft.Item)
		return
	}
	c := w.collection(draft.Item.Collection)
	if c == nil || c.Snapshot == nil {
		// Its collection is gone from the workspace: keep the work as a scratch request.
		document.ID = model.NewID()
		item := Item{Request: document.ID}
		e := newEditor(item, document)
		e.DroppedCredentials = dropped
		for _, row := range draft.FromFile {
			e.DroppedCredentials = append(e.DroppedCredentials, rowKind(row.Query)+" "+strconv.Itoa(row.Index+1))
		}
		w.editors[item] = e
		w.scratch = append(w.scratch, item)
		return
	}
	entry, found := c.Snapshot.Request(draft.Item.Request)
	unchanged := found && entry.Fingerprint == draft.Base
	for _, row := range draft.FromFile {
		rows, saved := document.HTTP.Headers, []model.KeyValue(nil)
		if row.Query {
			rows = document.HTTP.Query
		}
		if unchanged {
			saved = entry.Document.HTTP.Headers
			if row.Query {
				saved = entry.Document.HTTP.Query
			}
		}
		switch {
		case row.Index >= 0 && row.Index < len(saved) && row.Index < len(rows):
			rows[row.Index].Value = saved[row.Index].Value
		default:
			name := "A credential"
			if row.Index >= 0 && row.Index < len(rows) {
				name = rows[row.Index].Name
			}
			dropped = append(dropped, name+" ("+rowKind(row.Query)+")")
		}
	}
	e := newEditor(draft.Item, document)
	e.base, e.DroppedCredentials = draft.Base, dropped
	if found {
		saved := entry.Document
		e.Saved, e.Restriction, e.relativePath = &saved, entry.Restriction, entry.RelativePath
	}
	switch {
	case !found:
		e.restoreAsConflicting(FileDeleted)
	case !unchanged:
		e.restoreAsConflicting(FileChanged)
	}
	w.editors[draft.Item] = e
}
