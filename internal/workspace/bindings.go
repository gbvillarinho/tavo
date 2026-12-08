package workspace

import (
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// Editing variable bindings: saving, secrets in the credential store, local overrides and imports.

func (w *Workspace) bindings(scope Scope, c *Collection) []model.VariableBinding {
	switch {
	case scope.Kind == ScopeGlobal:
		return w.globals
	case c == nil || c.Snapshot == nil:
		return nil
	case scope.Kind == ScopeCollection:
		return c.Snapshot.Manifest.Variables
	}
	entry, _ := c.Snapshot.Environment(scope.Environment)
	return entry.Document.Variables
}

// SaveBindings replaces the variables of a scope in one write. New or changed literal values that look
// like credentials are not written as plain text unless credentials says so: the user is asked.
func (w *Workspace) SaveBindings(scope Scope, collection model.ID, bindings []model.VariableBinding, credentials string) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.saveBindings(bindings, scope, w.collection(collection), credentials)
}

func (w *Workspace) saveBindings(new []model.VariableBinding, scope Scope, c *Collection, credentials string) bool {
	// Two bindings with one id would share a secret and can't be told apart: refuse rather than write them.
	seen := map[model.ID]bool{}
	for _, b := range new {
		if seen[b.ID] {
			w.notice("The variables could not be saved.", fmt.Sprintf("Two variables have the same id (%s), so nothing was written.", b.ID))
			return false
		}
		seen[b.ID] = true
	}
	old := w.bindings(scope, c)
	if names := model.SensitiveNames(new, old); len(names) > 0 {
		switch credentials {
		case AskCredentials:
			prompt := &VariablePrompt{Kind: PromptSensitive, Names: names, Scope: scope, Bindings: new}
			if c != nil {
				prompt.Collection = c.ID
			}
			w.variablePrompt = prompt
			return false
		case StoreCredentials:
			ids := map[model.ID]bool{}
			for _, b := range new {
				if !slices.Contains(names, b.Name) || b.Secret {
					continue
				}
				i := slices.IndexFunc(old, func(o model.VariableBinding) bool { return o.ID == b.ID })
				if i < 0 || old[i].Secret || old[i].Value != b.Value || old[i].Name != b.Name {
					ids[b.ID] = true
				}
			}
			return w.storeInKeychain(ids, new, scope, c)
		}
	}
	if err := w.write(new, scope, c); err != nil {
		w.report(err, c)
		return false
	}
	return true
}

// MakeSecret moves the values of ids to the credential store and writes bindings with them as secrets.
func (w *Workspace) MakeSecret(scope Scope, collection model.ID, bindings []model.VariableBinding, ids []model.ID) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	set := map[model.ID]bool{}
	for _, id := range ids {
		set[id] = true
	}
	return w.storeInKeychain(set, bindings, scope, w.collection(collection))
}

// storeInKeychain writes the credential store first: if the file can't be written afterwards, the new
// items are removed again, so nothing is half done.
func (w *Workspace) storeInKeychain(ids map[model.ID]bool, bindings []model.VariableBinding, scope Scope, c *Collection) bool {
	old := slices.Clone(w.bindings(scope, c))
	updated := slices.Clone(bindings)
	// previous holds what each account had before: a replaced secret is put back, not deleted.
	previous := map[string]*string{}
	rollback := func() {
		for name, value := range previous {
			if value == nil {
				_ = w.options.Secrets.Delete(name)
			} else {
				_ = w.options.Secrets.Write(name, *value)
			}
		}
		w.secretsChanged()
	}
	for i := range updated {
		if !ids[updated[i].ID] || updated[i].Secret {
			continue
		}
		name := account(updated[i].ID, scope.Kind == ScopeGlobal, c)
		if name == "" {
			continue
		}
		var before *string
		if found, _ := w.options.Secrets.Contains(name); found {
			if value, _, err := w.options.Secrets.Read(name); err == nil {
				before = &value
			}
		}
		if err := w.options.Secrets.Write(name, updated[i].Value); err != nil {
			rollback()
			w.notice("“"+updated[i].Name+"” was not stored in the Keychain.", err.Error()+" Nothing was changed.")
			return false
		}
		previous[name] = before
		updated[i].Value, updated[i].Secret = "", true
	}
	if err := w.write(updated, scope, c); err != nil {
		rollback()
		w.report(err, c)
		return false
	}
	w.secretsChanged()
	// A value that was in a shared file may still be in its Git history.
	var exposed []string
	for _, b := range old {
		if ids[b.ID] && !b.Secret && b.Value != "" {
			exposed = append(exposed, b.Name)
		}
	}
	if scope.Kind != ScopeGlobal && len(exposed) > 0 {
		w.notice("Stored in the Keychain.", strings.Join(exposed, ", ")+" no longer appear in the collection files. If the previous values were committed to Git, they remain in its history: consider rotating them.")
	}
	return true
}

// MakePlain makes a secret binding plain again: the value is written to the file first, then the stored
// item is removed (a failure there leaves an unused item and is reported).
func (w *Workspace) MakePlain(scope Scope, collection, binding model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	updated := slices.Clone(w.bindings(scope, c))
	i := slices.IndexFunc(updated, func(b model.VariableBinding) bool { return b.ID == binding })
	if i < 0 {
		return
	}
	name := account(binding, scope.Kind == ScopeGlobal, c)
	value := ""
	if name != "" {
		stored, _, err := w.options.Secrets.Read(name)
		if err != nil {
			w.notice("The value of “"+updated[i].Name+"” could not be read.", err.Error())
			return
		}
		value = stored
	}
	updated[i].Value, updated[i].Secret = value, false
	if err := w.write(updated, scope, c); err != nil {
		w.report(err, c)
		return
	}
	if name != "" {
		w.removeSecrets([]string{name}, updated[i].Name)
	}
}

// DeleteBinding removes a variable and its stored value.
func (w *Workspace) DeleteBinding(scope Scope, collection, binding model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	old := w.bindings(scope, c)
	i := slices.IndexFunc(old, func(b model.VariableBinding) bool { return b.ID == binding })
	if i < 0 {
		return
	}
	removed := old[i]
	if err := w.write(slices.Delete(slices.Clone(old), i, i+1), scope, c); err != nil {
		w.report(err, c)
		return
	}
	if name := account(binding, scope.Kind == ScopeGlobal, c); removed.Secret && name != "" {
		w.removeSecrets([]string{name}, removed.Name)
	}
	if c != nil {
		if _, ok := c.Overrides[binding.String()]; ok {
			delete(c.Overrides, binding.String())
			w.persistLocal()
		}
	}
}

// SetSecretValue sets the value of a secret binding on this computer. Only the credential store changes.
func (w *Workspace) SetSecretValue(scope Scope, collection, binding model.ID, value string) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	name := account(binding, scope.Kind == ScopeGlobal, c)
	if name == "" {
		return
	}
	if err := w.options.Secrets.Write(name, value); err != nil {
		label := ""
		for _, b := range w.bindings(scope, c) {
			if b.ID == binding {
				label = b.Name
			}
		}
		w.notice("“"+label+"” was not stored in the Keychain.", err.Error())
	}
	w.secretsChanged()
}

// SetOverride sets this computer's own value for a shared literal binding (nil removes it). Kept in
// local.json.
func (w *Workspace) SetOverride(collection model.ID, binding model.VariableBinding, value *string, credentials string) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if c := w.collection(collection); c != nil {
		w.setOverride(c, binding, value, credentials)
	}
}

func (w *Workspace) setOverride(c *Collection, binding model.VariableBinding, value *string, credentials string) {
	if value != nil && credentials == AskCredentials && model.IsSensitiveName(binding.Name) && model.HoldsLiteralCredential(*value) {
		w.variablePrompt = &VariablePrompt{Kind: PromptSensitiveOverride, Names: []string{binding.Name}, Binding: binding.ID, Collection: c.ID, Value: *value}
		return
	}
	if value == nil {
		delete(c.Overrides, binding.ID.String())
	} else {
		c.Overrides[binding.ID.String()] = *value
	}
	w.persistLocal()
}

// AnswerVariablePrompt applies the answer to a question: StoreCredentials or PlainTextAnyway. Empty
// dismisses it (also for a notice).
func (w *Workspace) AnswerVariablePrompt(answer string) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	prompt := w.variablePrompt
	w.variablePrompt = nil
	if prompt == nil || answer == AskCredentials {
		return
	}
	c := w.collection(prompt.Collection)
	switch prompt.Kind {
	case PromptSensitive:
		w.saveBindings(prompt.Bindings, prompt.Scope, c, answer)
	case PromptSensitiveOverride:
		if c != nil && answer == PlainTextAnyway {
			w.setOverride(c, model.VariableBinding{ID: prompt.Binding, Name: prompt.Names[0]}, &prompt.Value, PlainTextAnyway)
		}
	}
}

var errCollectionUnavailable = errors.New("The collection is not available.")

func (w *Workspace) write(bindings []model.VariableBinding, scope Scope, c *Collection) error {
	if scope.Kind == ScopeGlobal {
		w.globals = slices.Clone(bindings)
		w.persistLocal()
		return nil
	}
	if c == nil || c.store == nil || c.Snapshot == nil {
		return errCollectionUnavailable
	}
	if scope.Kind == ScopeCollection {
		manifest := c.Snapshot.Manifest
		manifest.Variables = bindings
		if _, err := c.store.SaveManifest(manifest, storage.SaveOptions{BasedOn: c.Snapshot.ManifestFingerprint, AllowSensitiveValues: true}); err != nil {
			return err
		}
	} else {
		entry, ok := c.Snapshot.Environment(scope.Environment)
		if !ok {
			return errCollectionUnavailable
		}
		document := entry.Document
		document.Variables = bindings
		if _, err := c.store.SaveEnvironment(document, storage.SaveOptions{BasedOn: entry.Fingerprint, AllowSensitiveValues: true}); err != nil {
			return err
		}
	}
	w.refreshSnapshot(c)
	return nil
}

// report explains a failed variable write. A conflict reloads the variables from disk instead of
// overwriting them; the user makes the edit again.
func (w *Workspace) report(err error, c *Collection) {
	if storage.KindOf(err) == storage.ModifiedExternally && c != nil {
		w.refresh(c)
		w.notice("The variables changed outside Tavo.", "Your edit was not applied, so nothing was overwritten. The variables now show the version on disk; make the edit again.")
		return
	}
	w.notice("The variables could not be saved.", err.Error())
}

// removeSecrets deletes stored values; a failure is reported only when name says which variable it was.
func (w *Workspace) removeSecrets(accounts []string, name string) {
	for _, a := range accounts {
		if err := w.options.Secrets.Delete(a); err != nil && name != "" {
			w.notice("The Keychain item for “"+name+"” could not be removed.", err.Error()+" It is no longer used; you can delete it in Keychain Access (service “Tavo”).")
		}
	}
	w.secretsChanged()
}

func (w *Workspace) secretsChanged() { clear(w.secretPresence) }

// Import

// What to do with an imported name that already exists in the target scope.
const (
	ReplaceExisting = "replace"
	KeepExisting    = "keepExisting"
)

// ImportRow is one variable in the import preview, with the user's choices.
type ImportRow struct {
	Name    string `json:"name"`
	Value   string `json:"value"`
	Include bool   `json:"include"`
	Secret  bool   `json:"secret"`
	// Duplicate is required when the name already exists.
	Duplicate string `json:"duplicate"`
}

// ParseVariables reads pasted .env or JSON text into preview rows.
func ParseVariables(text string) ([]ImportRow, error) {
	imported, err := variables.ParseImport(text)
	if err != nil {
		return nil, err
	}
	rows := make([]ImportRow, len(imported))
	for i, v := range imported {
		rows[i] = ImportRow{Name: v.Name, Value: v.Value, Include: true, Secret: v.LooksSecret()}
	}
	return rows, nil
}

// mergeImport is the scope's bindings after the import, the ids to store in the credential store, and
// replaced secrets that became plain. ok is false while a duplicate has no choice or a name is invalid.
func mergeImport(rows []ImportRow, existing []model.VariableBinding) (bindings []model.VariableBinding, secretIDs map[model.ID]bool, unused []model.ID, ok bool) {
	bindings, secretIDs = slices.Clone(existing), map[model.ID]bool{}
	for _, row := range rows {
		if !row.Include {
			continue
		}
		if !template.IsValidName(row.Name) {
			return nil, nil, nil, false
		}
		i := slices.IndexFunc(bindings, func(b model.VariableBinding) bool { return b.Name == row.Name })
		if i < 0 {
			binding := model.VariableBinding{ID: model.NewID(), Name: row.Name, Value: row.Value, Enabled: true}
			bindings = append(bindings, binding)
			i = len(bindings) - 1
		} else {
			switch row.Duplicate {
			case KeepExisting:
				continue
			case ReplaceExisting:
				if bindings[i].Secret && !row.Secret {
					unused = append(unused, bindings[i].ID)
				}
				bindings[i].Value, bindings[i].Secret, bindings[i].Enabled = row.Value, false, true
			default:
				return nil, nil, nil, false
			}
		}
		if row.Secret {
			secretIDs[bindings[i].ID] = true
		}
	}
	return bindings, secretIDs, unused, true
}

// ImportVariables adds imported variables to a scope. Every name already in the scope needs an explicit
// choice; rows marked secret go to the credential store.
func (w *Workspace) ImportVariables(scope Scope, collection model.ID, rows []ImportRow) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	bindings, secretIDs, unused, ok := mergeImport(rows, w.bindings(scope, c))
	if !ok || !w.storeInKeychain(secretIDs, bindings, scope, c) {
		return false
	}
	// Replaced secrets that became plain values no longer need their stored item.
	var accounts []string
	for _, id := range unused {
		if name := account(id, scope.Kind == ScopeGlobal, c); name != "" {
			accounts = append(accounts, name)
		}
	}
	w.removeSecrets(accounts, "")
	return true
}
