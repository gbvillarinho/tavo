package workspace

import (
	"context"
	"reflect"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// Item is what the sidebar can select and a tab shows. Requests are keyed by workspace collection,
// because copied collections share request ids. A zero Collection is a scratch request.
type Item struct {
	Collection model.ID `json:"collection,omitzero"`
	Request    model.ID `json:"request"`
}

func (i Item) Scratch() bool { return i.Collection.IsZero() }

func (i Item) compare(other Item) int {
	if c := slices.Compare(i.Collection[:], other.Collection[:]); c != 0 {
		return c
	}
	return slices.Compare(i.Request[:], other.Request[:])
}

// How the file an editor was loaded from compares with the disk.
const (
	FileCurrent = "current"
	// FileChanged: changed outside Tavo while the editor has unsaved changes.
	FileChanged = "changedOnDisk"
	FileDeleted = "deleted"
	// FileUnreadable: present but can't be read right now (for example, mid-way through a Git checkout).
	FileUnreadable = "unreadable"
)

type FileState struct {
	Kind   string `json:"kind"`
	Reason string `json:"reason,omitempty"`
}

// Result is one Send and the context it was made in. Resolution is the frozen snapshot: the request as
// sent, its masked display copy, and the secrets to redact from what Tavo shows about it.
type Result struct {
	Execution transport.Execution
	// Draft is the request as it was when Send was pressed, before variables were substituted.
	Draft      model.HTTPRequest
	Resolution variables.RequestResolution
	// Environment is the one in effect, or "".
	Environment string
}

// Editor is one open request: its editable draft, the last saved version, and its executions.
type Editor struct {
	Item  Item
	Draft model.RequestDocument
	// Saved is the version on disk; nil for a scratch request.
	Saved *model.RequestDocument
	// Restriction is why the file can't be written (and maybe not sent).
	Restriction *storage.Restriction
	File        FileState
	// KeepsMine: "Keep Mine" was chosen for the current external change.
	KeepsMine bool
	// DroppedCredentials are credential values typed into the draft that were not kept when Tavo last quit.
	DroppedCredentials []string
	// VariableCollection is, for a scratch request, the collection whose variables and environment it uses.
	VariableCollection *model.ID

	Running      bool
	LastResult   *Result
	LastResponse *Result
	// SendProblems say why the last Send was not made; cleared by the next one.
	SendProblems []variables.Problem
	// ConfirmingSendIn is the environment asking for confirmation before this request is sent.
	ConfirmingSendIn string
	SavePrompt       *SavePrompt
	// SaveSheet: a scratch request is asking where to be saved.
	SaveSheet bool
	// base is the version of the file Saved was read from. Saves are refused if it no longer matches.
	base         storage.Fingerprint
	relativePath string
	cancel       context.CancelFunc
	// urlText is what was last typed in the URL field, shown as typed while it still describes the request.
	urlText string
}

func newEditor(item Item, document model.RequestDocument) *Editor {
	return &Editor{Item: item, Draft: document, File: FileState{Kind: FileCurrent}}
}

func editorFor(item Item, entry storage.RequestEntry) *Editor {
	e := newEditor(item, entry.Document)
	saved := entry.Document
	e.Saved, e.Restriction, e.base, e.relativePath = &saved, entry.Restriction, entry.Fingerprint, entry.RelativePath
	return e
}

// same compares documents by content: an empty list and an absent one are the same.
func same(a, b model.RequestDocument) bool { return reflect.DeepEqual(a.Normalized(), b.Normalized()) }

func sameRequest(a, b model.HTTPRequest) bool {
	return same(model.RequestDocument{HTTP: a}, model.RequestDocument{HTTP: b})
}

// hasUnsavedChanges: scratch requests count once they contain anything. A collection request with no
// known saved version (its file is gone, or changed while Tavo was closed) is always unsaved.
func (e *Editor) hasUnsavedChanges() bool {
	if e.Saved == nil {
		return !e.Item.Scratch() || !sameRequest(e.Draft.HTTP, model.NewHTTPRequest())
	}
	return !same(e.Draft, *e.Saved)
}

func (e *Editor) canSend() bool {
	if e.Restriction != nil && e.Restriction.Kind == "unsupportedContent" {
		return false
	}
	return !e.Running
}

// resultIsStale: the result was produced by a request that differs from the current draft.
func (e *Editor) resultIsStale() bool {
	return e.LastResult != nil && !sameRequest(e.LastResult.Draft, e.Draft.HTTP)
}

func (e *Editor) stop() {
	if e.cancel != nil {
		e.cancel()
	}
}

// adopt takes the version on disk, discarding the draft (the caller makes sure that is wanted).
func (e *Editor) adopt(entry storage.RequestEntry) {
	saved := entry.Document
	e.Saved, e.Draft = &saved, entry.Document
	e.rebase(entry)
}

// rebase is for a file that changed only in ways the draft doesn't conflict with (its position, or a
// rename made from the sidebar): take those fields and keep the rest of the draft.
func (e *Editor) rebase(entry storage.RequestEntry) {
	if e.Saved != nil && e.Draft.Name == e.Saved.Name {
		e.Draft.Name = entry.Document.Name
	}
	e.Draft.Order = entry.Document.Order
	saved := entry.Document
	e.Saved, e.base, e.relativePath, e.Restriction = &saved, entry.Fingerprint, entry.RelativePath, entry.Restriction
	e.File = FileState{Kind: FileCurrent}
	e.KeepsMine = false
}

// differsOnlyInPlacement: entry differs from the saved version only in name and position.
func (e *Editor) differsOnlyInPlacement(entry storage.RequestEntry) bool {
	if e.Saved == nil {
		return false
	}
	saved := *e.Saved
	saved.Name, saved.Order = entry.Document.Name, entry.Document.Order
	return same(saved, entry.Document)
}

// didSave binds the editor to the file it was saved to. The rest of the draft is kept: it may hold values
// that were left out of the file (credentials) or edits made while the save was in progress. The saved
// name is adopted only if the draft still has submittedName; otherwise the user renamed the request
// meanwhile, and that edit wins (and shows as unsaved).
func (e *Editor) didSave(entry storage.RequestEntry, collection model.ID, submittedName string) {
	e.Item = Item{Collection: collection, Request: entry.ID()}
	saved := entry.Document
	e.Saved = &saved
	e.Draft.ID = entry.Document.ID
	if e.Draft.Name == submittedName {
		e.Draft.Name = entry.Document.Name
	}
	e.Draft.Order = entry.Document.Order
	e.Restriction, e.base, e.relativePath = entry.Restriction, entry.Fingerprint, entry.RelativePath
	e.File = FileState{Kind: FileCurrent}
	e.KeepsMine = false
	e.VariableCollection = nil
	e.SaveSheet = false
}

// restoreAsConflicting is for a draft restored from the last session whose file changed (or vanished)
// while Tavo was closed: the version it was based on is unknown, so it is shown as conflicting.
func (e *Editor) restoreAsConflicting(state string) {
	e.Saved = nil
	e.File = FileState{Kind: state}
}

// DisplayURL is the URL with the enabled query rows appended, as the URL field shows it. "&", "#" and,
// in names, "=" are shown percent-encoded (as they are sent), so the text parses back into the same rows.
func DisplayURL(r model.HTTPRequest) string {
	base, fragment, hasFragment := strings.Cut(r.URL, "#")
	var pairs []string
	for _, row := range r.Query {
		if row.Enabled && !blank(row) {
			pairs = append(pairs, escapeQuery(row.Name, true)+"="+escapeQuery(row.Value, false))
		}
	}
	if len(pairs) > 0 {
		separator := "?"
		if strings.Contains(base, "?") {
			separator = "&"
		}
		base += separator + strings.Join(pairs, "&")
	}
	if hasFragment {
		base += "#" + fragment
	}
	return base
}

// setDisplayURL applies text typed in the URL field. Enabled rows are replaced in order. Disabled and
// blank rows keep their positions because the field doesn't show them.
func setDisplayURL(r *model.HTTPRequest, text string) {
	url, parsed := parseURL(text)
	r.URL = url
	rows := []model.KeyValue{}
	for _, row := range r.Query {
		if !row.Enabled || blank(row) {
			rows = append(rows, row)
		} else if len(parsed) > 0 {
			row.Name, row.Value = parsed[0].Name, parsed[0].Value
			rows, parsed = append(rows, row), parsed[1:]
		}
	}
	r.Query = append(rows, parsed...)
}

// URLShownBy reports whether text already describes the URL and enabled rows, so the field can keep it as typed.
func URLShownBy(r model.HTTPRequest, text string) bool {
	url, parsed := parseURL(text)
	var shown []model.KeyValue
	for _, row := range r.Query {
		if row.Enabled && !blank(row) {
			shown = append(shown, row)
		}
	}
	return url == r.URL && slices.EqualFunc(parsed, shown, func(a, b model.KeyValue) bool { return a.Name == b.Name && a.Value == b.Value })
}

// parseURL splits URL text into the stored URL (without query, with fragment) and query rows, keeping
// duplicates, empty values and percent-encodings as typed.
func parseURL(text string) (string, []model.KeyValue) {
	withoutFragment, fragment, hasFragment := strings.Cut(text, "#")
	url, query, hasQuery := strings.Cut(withoutFragment, "?")
	if hasFragment {
		url += "#" + fragment
	}
	var rows []model.KeyValue
	if hasQuery {
		for _, pair := range strings.Split(query, "&") {
			name, value, _ := strings.Cut(pair, "=")
			if name != "" || value != "" {
				rows = append(rows, model.KeyValue{Name: name, Value: value, Enabled: true})
			}
		}
	}
	return url, rows
}

func blank(row model.KeyValue) bool { return row.Name == "" && row.Value == "" }

func escapeQuery(text string, isName bool) string {
	text = strings.ReplaceAll(strings.ReplaceAll(text, "&", "%26"), "#", "%23")
	if isName {
		text = strings.ReplaceAll(text, "=", "%3D")
	}
	return text
}

// Editors

// NewScratch makes an empty scratch request.
func (w *Workspace) NewScratch() Item {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.newScratch()
}

func newDocument() model.RequestDocument {
	return model.RequestDocument{ID: model.NewID(), Name: "Untitled Request", Auth: model.Auth{Type: model.AuthInherit}, HTTP: model.NewHTTPRequest()}
}

func (w *Workspace) newScratch() Item {
	document := newDocument()
	item := Item{Request: document.ID}
	w.editors[item] = newEditor(item, document)
	w.scratch = append(w.scratch, item)
	return item
}

// editor is the editor for an item, created from the collection snapshot on first use.
func (w *Workspace) editor(item Item) *Editor {
	if e := w.editors[item]; e != nil {
		return e
	}
	c := w.collection(item.Collection)
	if c == nil || c.Snapshot == nil {
		return nil
	}
	entry, ok := c.Snapshot.Request(item.Request)
	if !ok {
		return nil
	}
	e := editorFor(item, entry)
	w.editors[item] = e
	return e
}

// discardEditor forgets an editor: its request in flight is canceled, since nothing could show or stop it.
func (w *Workspace) discardEditor(item Item) {
	if e := w.editors[item]; e != nil {
		e.stop()
		delete(w.editors, item)
	}
	w.scratch = slices.DeleteFunc(w.scratch, func(other Item) bool { return other == item })
}

// edit runs a change on an open editor.
func (w *Workspace) edit(item Item, change func(*Editor)) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if e := w.editor(item); e != nil {
		change(e)
		w.pinIfEdited(e)
	}
}

// UpdateDraft replaces the draft with what the user typed. The request keeps its id.
func (w *Workspace) UpdateDraft(item Item, document model.RequestDocument) {
	w.edit(item, func(e *Editor) {
		document.ID = e.Draft.ID
		e.Draft = document
	})
}

// SetDisplayURL applies the URL field's text to the draft's URL and query rows.
func (w *Workspace) SetDisplayURL(item Item, text string) {
	w.edit(item, func(e *Editor) {
		setDisplayURL(&e.Draft.HTTP, text)
		e.urlText = text
	})
}

// EditRequest replaces the draft's request with what the user typed in the editor.
func (w *Workspace) EditRequest(item Item, request model.HTTPRequest) {
	w.edit(item, func(e *Editor) { e.Draft.HTTP = request })
}

// urlField is what the URL field shows.
func (e *Editor) urlField() string {
	if URLShownBy(e.Draft.HTTP, e.urlText) {
		return e.urlText
	}
	return DisplayURL(e.Draft.HTTP)
}

// SetVariableCollection chooses whose variables a scratch request uses.
func (w *Workspace) SetVariableCollection(item Item, collection *model.ID) {
	w.edit(item, func(e *Editor) { e.VariableCollection = collection })
}

// KeepMine hides the changed-on-disk banner until the next change. The file is still never overwritten
// without Replace.
func (w *Workspace) KeepMine(item Item) { w.edit(item, func(e *Editor) { e.KeepsMine = true }) }

func (w *Workspace) DismissDroppedCredentials(item Item) {
	w.edit(item, func(e *Editor) { e.DroppedCredentials = nil })
}

func (w *Workspace) DismissSendProblems(item Item) {
	w.edit(item, func(e *Editor) { e.SendProblems = nil })
}

func (w *Workspace) DismissSendConfirmation(item Item) {
	w.edit(item, func(e *Editor) { e.ConfirmingSendIn = "" })
}

func (w *Workspace) DismissSavePrompt(item Item) {
	w.edit(item, func(e *Editor) { e.SavePrompt, e.SaveSheet = nil, false })
}

// Sending

// Send sends a request with the variables in effect now. Unresolved variables block it; an environment
// that asks for confirmation asks first (confirmed once the user agreed). The draft and variables are
// frozen: later edits and environment changes don't affect the request in flight. The channel is closed
// when the send ends; it is nil if nothing was started.
func (w *Workspace) Send(item Item, confirmed bool) <-chan struct{} {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil || !e.canSend() {
		return nil
	}
	c := w.variableCollection(e)
	assembled := w.sendContext(e)
	preview := assembled.ResolveRequest(e.Draft.HTTP, w.previewLookup(c))
	if !preview.CanSend() {
		e.SendProblems = preview.Problems
		return nil
	}
	if environment, ok := c.activeEnvironment(); ok && !confirmed && environment.Document.ConfirmBeforeSending {
		e.ConfirmingSendIn = environment.Document.Name
		return nil
	}
	e.ConfirmingSendIn = ""
	e.SendProblems = nil
	e.Running = true
	ctx, cancel := context.WithCancel(context.Background())
	e.cancel = cancel
	draft := e.Draft.HTTP
	draft.Query, draft.Headers = slices.Clone(draft.Query), slices.Clone(draft.Headers)
	lookup := w.secretLookup(c)
	environment := ""
	if assembled.Environment != nil {
		environment = assembled.Environment.Name
	}
	done := make(chan struct{})
	// Secret values are read here, off the caller's goroutine: the credential store may block.
	go func() {
		defer close(done)
		defer cancel()
		resolution := assembled.ResolveRequest(draft, lookup)
		var result *Result
		if resolution.CanSend() {
			result = &Result{Execution: w.executor.Execute(ctx, resolution.Request), Draft: draft, Resolution: resolution, Environment: environment}
		}
		w.mu.Lock()
		e.Running, e.cancel = false, nil
		if result == nil {
			e.SendProblems = resolution.Problems
		} else {
			e.LastResult = result
			if result.Execution.Response != nil {
				e.LastResponse = result
			}
		}
		w.mu.Unlock()
		w.changed()
	}()
	return done
}

// Cancel stops the request in flight.
func (w *Workspace) Cancel(item Item) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if e := w.editors[item]; e != nil {
		e.stop()
	}
}
