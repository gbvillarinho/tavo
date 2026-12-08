package workspace

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
)

// Import and export as the app does them. Previewing reads files and writes nothing, without holding the
// workspace; the writes are here.

// ImportAsNewCollection writes the plan as a new collection folder name inside parent, adds it to the
// sidebar and stores the recognized credentials under it. createParent makes the default location.
func (w *Workspace) ImportAsNewCollection(ctx context.Context, plan *interchange.ImportPlan, name, parent string, createParent bool) (model.ID, error) {
	destination := filepath.Join(parent, name)
	prepared := plan.PrepareNewCollection(name)
	if createParent {
		if err := os.MkdirAll(parent, 0o755); err != nil {
			return model.ID{}, err
		}
	}
	if err := interchange.CreateImported(ctx, prepared, destination); err != nil {
		return model.ID{}, err
	}
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	// An imported Tavo collection keeps its id; if this computer knows that id, the folder is a copy.
	c := w.addCollection(destination, Separate)
	if c == nil {
		detail := w.alert
		w.alert = ""
		if detail == "" {
			detail = "It could not be opened."
		}
		return model.ID{}, errors.New("The collection was created at " + destination + ", but " + detail)
	}
	all := map[model.ID]bool{}
	for id := range prepared.SecretValues {
		all[id] = true
	}
	if failed := w.storeImportedSecrets(prepared, c, all); len(failed) > 0 {
		return c.ID, errors.New("The collection was imported, but " + unsavedSecretsMessage(failed))
	}
	return c.ID, nil
}

// ImportIntoCollection adds the import to an open collection in one journaled operation. Values for new
// secret variables go to the credential store first and are removed again if the files can't be written; a
// value replacing an existing secret is stored only after the files are written, so a failure never loses
// the old one. It returns the folder or request added, if any.
func (w *Workspace) ImportIntoCollection(ctx context.Context, prepared *interchange.PreparedImport, collection model.ID) (*model.ID, error) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	if c == nil || c.store == nil || c.Snapshot == nil {
		return nil, errors.New("The collection is no longer open.")
	}
	existing := map[model.ID]bool{}
	for _, b := range c.Snapshot.Manifest.Variables {
		existing[b.ID] = true
	}
	for _, environment := range c.Snapshot.Environments {
		for _, b := range environment.Document.Variables {
			existing[b.ID] = true
		}
	}
	fresh, replacing := map[model.ID]bool{}, map[model.ID]bool{}
	for id := range prepared.SecretValues {
		if existing[id] {
			replacing[id] = true
		} else {
			fresh[id] = true
		}
	}
	undo := func() {
		for id := range fresh {
			_ = w.options.Secrets.Delete(secrets.Account(c.ID, id))
		}
		w.secretsChanged()
	}
	if failed := w.storeImportedSecrets(prepared, c, fresh); len(failed) > 0 {
		undo()
		return nil, errors.New("Nothing was imported: " + unsavedSecretsMessage(failed))
	}
	added, err := interchange.CommitImport(ctx, c.store, prepared)
	w.refreshSnapshot(c)
	if err != nil {
		undo()
		return nil, err
	}
	w.reconcileEditors(c)
	if late := w.storeImportedSecrets(prepared, c, replacing); len(late) > 0 {
		return added, errors.New("The import was added, but " + unsavedSecretsMessage(late))
	}
	return added, nil
}

// storeImportedSecrets stores the values of ids under c and returns the names that failed.
func (w *Workspace) storeImportedSecrets(prepared *interchange.PreparedImport, c *Collection, ids map[model.ID]bool) []string {
	if len(ids) == 0 {
		return nil
	}
	names := map[model.ID]string{}
	for _, b := range prepared.Content.Manifest.Variables {
		names[b.ID] = b.Name
	}
	for _, environment := range prepared.Content.Environments {
		for _, b := range environment.Variables {
			names[b.ID] = b.Name
		}
	}
	var failed []string
	for id, value := range prepared.SecretValues {
		if !ids[id] {
			continue
		}
		if err := w.options.Secrets.Write(secrets.Account(c.ID, id), value); err != nil {
			name := names[id]
			if name == "" {
				name = "variable"
			}
			failed = append(failed, name)
		}
	}
	w.secretsChanged()
	return failed
}

func unsavedSecretsMessage(names []string) string {
	quoted := make([]string, len(names))
	for i, name := range names {
		quoted[i] = "“" + name + "”"
	}
	rest := "variables exist without a value; set them"
	if len(names) == 1 {
		rest = "variable exists without a value; set it"
	}
	return "the Keychain did not accept the value of " + strings.Join(quoted, ", ") + ". The " + rest + " in Environments and Variables."
}

// PasteCurl fills the editor from a pasted curl command. Nothing is sent or saved. handled is false when
// the text is not a curl command (it is then pasted as text); previous is set when the request was
// replaced, to undo it with SetRequest.
func (w *Workspace) PasteCurl(ctx context.Context, item Item, text string) (previous *model.HTTPRequest, handled bool) {
	if !interchange.LooksLikeCurl(text) {
		return nil, false
	}
	request, findings, err := interchange.CurlRequest(ctx, text)
	if err != nil {
		w.Alert("The curl command was not used: " + err.Error())
		return nil, true
	}
	w.edit(item, func(e *Editor) {
		before := e.Draft.HTTP
		previous = &before
		e.Draft.HTTP = request
		e.Revision++
		var dropped []string
		for _, f := range findings {
			if f.Severity != interchange.Info {
				dropped = append(dropped, "• "+f.Message)
			}
		}
		if len(dropped) > 0 {
			w.alert = "The request was filled from the curl command, except:\n" + strings.Join(dropped, "\n")
		}
	})
	return previous, true
}

// SetRequest replaces the draft's HTTP request, as undoing a pasted command does.
func (w *Workspace) SetRequest(item Item, request model.HTTPRequest) {
	w.edit(item, func(e *Editor) {
		e.Draft.HTTP = request
		e.Revision++
	})
}

// EditedRequestCount counts edited, unsaved requests inside scope. Export reads the saved files, so these
// edits are left out.
func (w *Workspace) EditedRequestCount(collection model.ID, scope interchange.Scope) int {
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	if c == nil || c.Snapshot == nil {
		return 0
	}
	var ids []model.ID
	switch scope.Kind {
	case interchange.ScopeCollection:
		for _, r := range c.Snapshot.Requests {
			ids = append(ids, r.Document.ID)
		}
	case interchange.ScopeFolder, interchange.ScopeRequest:
		ids = requestsIn(c, scope.ID)
	}
	count := 0
	for _, id := range ids {
		if e := w.editors[Item{Collection: collection, Request: id}]; e != nil && e.hasUnsavedChanges() {
			count++
		}
	}
	return count
}

// PlanExport reads the collection again and previews the export. Nothing is written.
func (w *Workspace) PlanExport(collection model.ID, scope interchange.Scope, environments *interchange.Inclusion, format interchange.ExportFormat, options interchange.ExportOptions) (*interchange.ExportPlan, error) {
	w.mu.Lock()
	c := w.collection(collection)
	root := ""
	if c != nil {
		root = c.Path
		if c.Snapshot != nil {
			root = c.Snapshot.Root
		}
	}
	journal := w.journalDirectory()
	w.mu.Unlock()
	if c == nil {
		return nil, errors.New("The collection is no longer open.")
	}
	source, err := interchange.Capture(root, scope, environments, journal)
	if err != nil {
		return nil, err
	}
	return interchange.PlanExport(source, format, options)
}
