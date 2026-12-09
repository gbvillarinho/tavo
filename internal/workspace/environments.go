package workspace

import (
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// CreateEnvironment adds an environment and selects it.
func (w *Workspace) CreateEnvironment(collection model.ID, name string, bindings []model.VariableBinding) (model.ID, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	if c == nil || c.store == nil {
		return model.ID{}, false
	}
	entry, err := c.store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: name, Variables: append([]model.VariableBinding{}, bindings...)}, storage.SaveOptions{AllowSensitiveValues: true})
	if err != nil {
		w.notice("The environment could not be created.", err.Error())
		return model.ID{}, false
	}
	w.refreshSnapshot(c)
	id := entry.Document.ID
	w.selectEnvironment(c, &id)
	return id, true
}

// CreateEnvironmentFrom copies shared variables without copying local overrides or secret values.
func (w *Workspace) CreateEnvironmentFrom(collection, source model.ID, name string) (model.ID, bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c, entry, ok := w.environment(collection, source)
	if !ok {
		w.notice("The environment could not be created.", "The source environment is no longer available.")
		return model.ID{}, false
	}
	bindings := slices.Clone(entry.Document.Variables)
	for i := range bindings {
		bindings[i].ID = model.NewID()
		if bindings[i].Secret {
			bindings[i].Value = ""
		}
	}
	document := model.EnvironmentDocument{ID: model.NewID(), Name: name, Variables: bindings, ConfirmBeforeSending: entry.Document.ConfirmBeforeSending}
	created, err := c.store.SaveEnvironment(document, storage.SaveOptions{AllowSensitiveValues: true})
	if err != nil {
		w.notice("The environment could not be created.", err.Error())
		return model.ID{}, false
	}
	w.refreshSnapshot(c)
	id := created.Document.ID
	w.selectEnvironment(c, &id)
	return id, true
}

// environment finds a collection's environment, for the operations on one.
func (w *Workspace) environment(collection, environment model.ID) (*Collection, storage.EnvironmentEntry, bool) {
	c := w.collection(collection)
	if c == nil || c.store == nil || c.Snapshot == nil {
		return nil, storage.EnvironmentEntry{}, false
	}
	entry, ok := c.Snapshot.Environment(environment)
	return c, entry, ok
}

// DuplicateEnvironment copies an environment with new ids. Secret values are copied on this computer only
// when asked; those that can't be copied are listed and show as "not set".
func (w *Workspace) DuplicateEnvironment(collection, environment model.ID, copySecretValues bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c, entry, ok := w.environment(collection, environment)
	if !ok {
		return
	}
	document := entry.Document
	document.ID = model.NewID()
	document.Name += " copy"
	document.Variables = slices.Clone(document.Variables)
	var copied, notCopied []string
	for i := range document.Variables {
		old := document.Variables[i]
		document.Variables[i].ID = model.NewID()
		if !old.Secret || !copySecretValues {
			continue
		}
		value, found, err := w.options.Secrets.Read(secrets.Account(c.ID, old.ID))
		to := secrets.Account(c.ID, document.Variables[i].ID)
		if err == nil && found && w.options.Secrets.Write(to, value) == nil {
			copied = append(copied, to)
		} else {
			notCopied = append(notCopied, old.Name)
		}
	}
	if _, err := c.store.SaveEnvironment(document, storage.SaveOptions{AllowSensitiveValues: true}); err != nil {
		w.removeSecrets(copied, "")
		w.notice("The environment could not be duplicated.", err.Error())
		return
	}
	w.refreshSnapshot(c)
	w.secretsChanged()
	if len(notCopied) > 0 {
		w.notice("Some secret values were not copied.", strings.Join(notCopied, ", ")+" are not set in “"+document.Name+"” on this Mac.")
	}
}

// UpdateEnvironment renames an environment or changes whether it asks before sending.
func (w *Workspace) UpdateEnvironment(collection, environment model.ID, name string, confirmBeforeSending bool) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c, entry, ok := w.environment(collection, environment)
	if !ok {
		return
	}
	document := entry.Document
	document.Name, document.ConfirmBeforeSending = name, confirmBeforeSending
	if _, err := c.store.SaveEnvironment(document, storage.SaveOptions{BasedOn: entry.Fingerprint, AllowSensitiveValues: true}); err != nil {
		w.report(err, c)
		return
	}
	w.refreshSnapshot(c)
}

// RequestsAffectedByDeleting names the requests that would have unresolved variables without an environment.
func (w *Workspace) RequestsAffectedByDeleting(collection, environment model.ID) []string {
	w.mu.Lock()
	defer w.mu.Unlock()
	names := []string{}
	c, entry, ok := w.environment(collection, environment)
	if !ok {
		return names
	}
	id := entry.Document.ID
	without, with := w.contextFor(c, nil, nil), w.contextFor(c, &id, nil)
	hidden := func(variables.SecretRef) variables.SecretLookup { return variables.SecretLookup{Hidden: true} }
	for _, request := range c.Snapshot.Requests {
		if len(with.ResolveRequest(request.Document.HTTP, hidden).Problems) < len(without.ResolveRequest(request.Document.HTTP, hidden).Problems) {
			names = append(names, request.Document.Name)
		}
	}
	return names
}

// DeleteEnvironment moves the environment file to the Trash. Its stored values are kept, so putting the
// file back restores the environment completely.
func (w *Workspace) DeleteEnvironment(collection, environment model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c, entry, ok := w.environment(collection, environment)
	if !ok {
		return
	}
	if err := c.store.TrashEnvironment(environment, entry.Fingerprint); err != nil {
		w.report(err, c)
		return
	}
	w.refreshSnapshot(c)
	if c.ActiveEnvironment != nil && *c.ActiveEnvironment == environment {
		w.selectEnvironment(c, nil)
	}
}

// MoveEnvironment changes the display order.
func (w *Workspace) MoveEnvironment(collection, environment model.ID, index int) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c, _, ok := w.environment(collection, environment)
	if !ok {
		return
	}
	if err := c.store.MoveEnvironment(environment, index); err != nil {
		w.report(err, c)
		return
	}
	w.refreshSnapshot(c)
}

// CreateVariable adds a variable to a scope (from a field: a missing reference, or a selection).
func (w *Workspace) CreateVariable(scope Scope, collection model.ID, name, value string, secret bool) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	c := w.collection(collection)
	binding := model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true}
	updated := append(slices.Clone(w.bindings(scope, c)), binding)
	if secret {
		return w.storeInKeychain(map[model.ID]bool{binding.ID: true}, updated, scope, c)
	}
	return w.saveBindings(updated, scope, c, AskCredentials)
}
