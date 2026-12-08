package workspace

import (
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// Where a set of variables lives.
const (
	ScopeEnvironment = "environment"
	ScopeCollection  = "collection"
	ScopeGlobal      = "global"
)

type Scope struct {
	Kind        string   `json:"kind"`
	Environment model.ID `json:"environment,omitzero"`
}

// What to do with a credential-like value about to be written as plain text.
const (
	AskCredentials   = ""
	StoreCredentials = "storeInKeychain"
	PlainTextAnyway  = "plainText"
)

// The kinds of VariablePrompt.
const (
	// PromptSensitive: literal values that look like credentials are about to be written to a file.
	PromptSensitive = "sensitive"
	// PromptSensitiveOverride: a local value that looks like a credential, for local.json.
	PromptSensitiveOverride = "sensitiveOverride"
	PromptNotice            = "notice"
)

// VariablePrompt is a question or notice about a variable change.
type VariablePrompt struct {
	Kind       string                  `json:"kind"`
	Names      []string                `json:"names,omitempty"`
	Scope      Scope                   `json:"scope"`
	Collection model.ID                `json:"collection,omitzero"`
	Bindings   []model.VariableBinding `json:"bindings,omitempty"`
	Binding    model.ID                `json:"binding,omitzero"`
	Value      string                  `json:"value,omitempty"`
	Title      string                  `json:"title,omitempty"`
	Message    string                  `json:"message,omitempty"`
}

func (w *Workspace) notice(title, message string) {
	w.variablePrompt = &VariablePrompt{Kind: PromptNotice, Title: title, Message: message}
}

// Context

// presence is whether a secret has a value on this computer.
type presence struct {
	missing bool
	problem string
}

// variableCollection is the collection whose variables a request uses: its own, or the one chosen for a
// scratch request. It may be nil.
func (w *Workspace) variableCollection(e *Editor) *Collection {
	if !e.Item.Scratch() {
		return w.collection(e.Item.Collection)
	}
	if e.VariableCollection == nil {
		return nil
	}
	return w.collection(*e.VariableCollection)
}

// contextFor assembles the variables of a collection with the given environment.
func (w *Workspace) contextFor(c *Collection, environment *model.ID, dynamic *variables.DynamicValues) variables.Context {
	var snapshot *storage.Snapshot
	overrides := map[model.ID]string{}
	if c != nil {
		snapshot, overrides = c.Snapshot, c.overrideValues()
	}
	return variables.Assemble(snapshot, environment, overrides, slices.Clone(w.globals), nil, dynamic)
}

// variableContext is what a request can see right now, for previews.
func (w *Workspace) variableContext(e *Editor) variables.Context {
	c := w.variableCollection(e)
	var environment *model.ID
	if c != nil {
		environment = c.ActiveEnvironment
	}
	return w.contextFor(c, environment, nil)
}

// sendContext is variableContext frozen for one Send: dynamic values are generated once.
func (w *Workspace) sendContext(e *Editor) variables.Context {
	context := w.variableContext(e)
	dynamic := variables.NewDynamicValues(time.Now(), model.NewID())
	context.Dynamic = &dynamic
	return context
}

// account is the credential-store account of a binding, or "" for a collection binding with no collection.
func account(binding model.ID, global bool, c *Collection) string {
	switch {
	case global:
		return secrets.GlobalAccount(binding)
	case c != nil:
		return secrets.Account(c.ID, binding)
	}
	return ""
}

// secretState says whether a secret has a value on this computer, without reading it where that could ask
// for access. Cached until Tavo changes a value.
func (w *Workspace) secretState(account string) presence {
	if account == "" {
		return presence{missing: true}
	}
	if cached, ok := w.secretPresence[account]; ok {
		return cached
	}
	var state presence
	found, err := w.options.Secrets.Contains(account)
	switch {
	case err != nil:
		state.problem = err.Error()
	case !found:
		state.missing = true
	}
	w.secretPresence[account] = state
	return state
}

// previewLookup answers for previews: values stay hidden.
func (w *Workspace) previewLookup(c *Collection) func(variables.SecretRef) variables.SecretLookup {
	return func(ref variables.SecretRef) variables.SecretLookup {
		state := w.secretState(account(ref.Binding, ref.Owner == variables.OwnerGlobal, c))
		switch {
		case state.problem != "":
			return variables.SecretLookup{Err: errors.New(state.problem)}
		case state.missing:
			return variables.SecretLookup{Missing: true}
		}
		return variables.SecretLookup{Hidden: true}
	}
}

// secretLookup reads values for a send. It is built under the mutex and called without it.
func (w *Workspace) secretLookup(c *Collection) func(variables.SecretRef) variables.SecretLookup {
	var local *model.ID
	if c != nil {
		id := c.ID
		local = &id
	}
	return variables.StoreLookup(w.options.Secrets, local)
}

// Preview is the request as it would be sent now, with secrets masked and dynamic values as written.
func (w *Workspace) Preview(item Item) variables.RequestResolution {
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return variables.RequestResolution{}
	}
	return w.preview(e)
}

func (w *Workspace) preview(e *Editor) variables.RequestResolution {
	return w.variableContext(e).ResolveRequest(e.Draft.HTTP, w.previewLookup(w.variableCollection(e)))
}

// SnippetRequest is the request for a snippet shared outside Tavo, with the variables in effect now.
// Secret variables are {{name}} placeholders, and are read only when includingSecrets. usesSecrets tells
// whether any secret is involved, to offer including them.
func (w *Workspace) SnippetRequest(item Item, includingSecrets bool) (request model.HTTPRequest, usesSecrets bool, problems []variables.Problem) {
	w.mu.Lock()
	e := w.editor(item)
	if e == nil {
		w.mu.Unlock()
		return model.NewHTTPRequest(), false, nil
	}
	context, c := w.sendContext(e), w.variableCollection(e)
	draft := e.Draft.HTTP
	draft.Query, draft.Headers = slices.Clone(draft.Query), slices.Clone(draft.Headers)
	lookup := w.previewLookup(c)
	// Previews keep dynamic values as written; so does a snippet until it includes real values.
	preview := context
	preview.Dynamic = nil
	placeholders := preview.ResolveRequestWithSecretPlaceholders(draft, lookup)
	usesSecrets = !sameRequest(placeholders.Display, preview.ResolveRequest(draft, lookup).Display)
	secretValues := w.secretLookup(c)
	w.mu.Unlock()
	if !includingSecrets || !usesSecrets {
		return placeholders.Display, usesSecrets, placeholders.Problems
	}
	resolution := context.ResolveRequest(draft, secretValues)
	return resolution.Request, usesSecrets, resolution.Problems
}

// Reveal reads one secret value because the user asked to see it.
func (w *Workspace) Reveal(global bool, collection, binding model.ID) (value string, found bool, err error) {
	w.mu.Lock()
	name := account(binding, global, w.collection(collection))
	w.mu.Unlock()
	if name == "" {
		return "", false, nil
	}
	return w.options.Secrets.Read(name)
}

// References

// The statuses of a TokenInfo.
const (
	TokenResolved = "resolved"
	TokenSecret   = "secret"
	TokenProblem  = "problem"
)

// TokenInfo is how a reference appears in a field: its value (masked if secret) and source, or the problem.
type TokenInfo struct {
	Status  string `json:"status"`
	Summary string `json:"summary"`
}

func tokenInfo(name string, context variables.Context, lookup func(variables.SecretRef) variables.SecretLookup) TokenInfo {
	resolution := context.Resolve("{{"+name+"}}", lookup)
	if len(resolution.Problems) > 0 {
		return TokenInfo{TokenProblem, resolution.Problems[0].Error()}
	}
	if strings.HasPrefix(name, "$") {
		return TokenInfo{TokenResolved, "Generated when the request is sent"}
	}
	source := ""
	if definition, ok := effective(context, name); ok {
		source = definition.Source.String()
		if definition.LocalOverride {
			source += ", this Mac's value"
		}
	}
	status := TokenResolved
	if resolution.ContainsSecret {
		status = TokenSecret
	}
	return TokenInfo{status, resolution.Display + " — " + source}
}

func definitionsNamed(context variables.Context, name string) []variables.Definition {
	var out []variables.Definition
	for _, d := range context.Definitions {
		if d.Name == name {
			out = append(out, d)
		}
	}
	return out
}

func effective(context variables.Context, name string) (variables.Definition, bool) {
	for _, d := range context.Definitions {
		if d.Name == name && d.Enabled {
			return d, true
		}
	}
	return variables.Definition{}, false
}

// completionNames are offered after {{: every variable visible to the request, then the dynamic values.
func completionNames(context variables.Context) []string {
	var names []string
	for _, d := range context.Definitions {
		names = append(names, d.Name)
	}
	slices.Sort(names)
	return append(slices.Compact(names), "$uuid", "$timestamp", "$isoTimestamp")
}

// Reference is everything the popover of a clicked {{name}} shows.
type Reference struct {
	Name string    `json:"name"`
	Info TokenInfo `json:"info"`
	// Editable: the value is plain text and can be changed in place.
	Editable *EditableSource `json:"editable,omitempty"`
	// Source describes where the value sent comes from; Shadowed, the other definitions.
	Source   string   `json:"source,omitempty"`
	Shadowed []string `json:"shadowed,omitempty"`
	// Secret is set when the value sent is a secret; Missing when it has no value here.
	Secret  *SecretReference `json:"secret,omitempty"`
	Missing bool             `json:"missing,omitempty"`
	// Undefined: no enabled definition, so one can be created.
	Undefined bool `json:"undefined,omitempty"`
}

type SecretReference struct {
	Global     bool     `json:"global"`
	Collection model.ID `json:"collection,omitzero"`
	Binding    model.ID `json:"binding"`
}

// ReferenceDetails describes one reference of a request.
func (w *Workspace) ReferenceDetails(item Item, name string) Reference {
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return Reference{Name: name}
	}
	c, context := w.variableCollection(e), w.variableContext(e)
	r := Reference{Name: name, Info: tokenInfo(name, context, w.previewLookup(c))}
	definitions := definitionsNamed(context, name)
	index := slices.IndexFunc(definitions, func(d variables.Definition) bool { return d.Enabled })
	r.Editable = w.editableSource(name, e)
	if index >= 0 {
		d := definitions[index]
		r.Source = d.Source.String()
		if d.LocalOverride {
			r.Source += ", this Mac's value"
		}
		if d.ValueKind == variables.SecretReferenceValue {
			global := d.Source.Kind == variables.SourceGlobal
			reference := SecretReference{Global: global, Binding: d.BindingID}
			if c != nil {
				reference.Collection = c.ID
			}
			r.Secret = &reference
			r.Missing = w.secretState(account(d.BindingID, global, c)).missing
		}
	} else {
		r.Undefined = !strings.HasPrefix(name, "$")
	}
	for _, d := range definitions[index+1:] {
		text := d.Source.String()
		if !d.Enabled {
			text += " (disabled)"
		}
		r.Shadowed = append(r.Shadowed, text)
	}
	return r
}

// EditableSource is the plain-text value a request sends for a name and where it comes from, so it can be
// edited beside the request.
type EditableSource struct {
	Binding       model.VariableBinding `json:"binding"`
	Scope         Scope                 `json:"scope"`
	LocalOverride bool                  `json:"localOverride"`
	Value         string                `json:"value"`
}

// editableSource is nil for secrets, dynamic and temporary values, and names that nothing defines.
func (w *Workspace) editableSource(name string, e *Editor) *EditableSource {
	c := w.variableCollection(e)
	d, ok := effective(w.variableContext(e), name)
	if !ok || d.BindingID.IsZero() || d.ValueKind != variables.TextValue {
		return nil
	}
	var scope Scope
	switch d.Source.Kind {
	case variables.SourceGlobal:
		scope = Scope{Kind: ScopeGlobal}
	case variables.SourceCollection:
		scope = Scope{Kind: ScopeCollection}
	case variables.SourceEnvironment:
		// Only the selected environment supplies values.
		if c == nil || c.ActiveEnvironment == nil {
			return nil
		}
		scope = Scope{Kind: ScopeEnvironment, Environment: *c.ActiveEnvironment}
	default:
		return nil
	}
	for _, binding := range w.bindings(scope, c) {
		if binding.ID == d.BindingID {
			return &EditableSource{Binding: binding, Scope: scope, LocalOverride: d.LocalOverride, Value: d.Value}
		}
	}
	return nil
}

// SetValue writes a new value where source says it comes from: this computer's value when that is what is
// sent, otherwise the shared binding (asking first when it looks like a credential, as anywhere else).
func (w *Workspace) SetValue(item Item, source EditableSource, value string) bool {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return false
	}
	if value == source.Value {
		return true
	}
	c := w.variableCollection(e)
	if source.LocalOverride {
		if c == nil {
			return false
		}
		w.setOverride(c, source.Binding, &value, AskCredentials)
		return true
	}
	all := slices.Clone(w.bindings(source.Scope, c))
	i := slices.IndexFunc(all, func(b model.VariableBinding) bool { return b.ID == source.Binding.ID })
	if i < 0 || all[i].Secret {
		return false
	}
	all[i].Value = value
	return w.saveBindings(all, source.Scope, c, AskCredentials)
}

// Usage

// Use is one name the open request reads.
type Use struct {
	// Binding is the one whose value is sent, if an enabled one is visible to the request.
	Binding model.ID `json:"binding,omitzero"`
	// Summary is its value (masked if secret) and source, or the problem.
	Summary   string `json:"summary"`
	IsProblem bool   `json:"isProblem"`
	// Source describes where the value comes from, or "".
	Source string `json:"source,omitempty"`
}

// RequestUsage is what the open request reads, so the rows it uses can be marked in place.
type RequestUsage struct {
	// Uses are the variables referenced directly by the request; dynamic values are not listed.
	Uses map[string]Use `json:"uses"`
	// Undefined are references no scope defines, in request order: no row exists to mark.
	Undefined []string `json:"undefined"`
}

// Marker is the mark beside a row the request reads: filled for the value that is sent, hollow for a
// definition that isn't (shadowed, disabled, or in an environment that isn't selected).
type Marker struct {
	InEffect  bool   `json:"inEffect"`
	IsProblem bool   `json:"isProblem"`
	Help      string `json:"help"`
}

// Marker is nil for a binding the request has nothing to do with.
func (u RequestUsage) Marker(binding model.VariableBinding) *Marker {
	if binding.Name == "" {
		return nil
	}
	use, ok := u.Uses[binding.Name]
	if !ok {
		// Only an environment that isn't selected can define a name the request can't see.
		if slices.Contains(u.Undefined, binding.Name) {
			return &Marker{Help: "Used by this request when this environment is selected"}
		}
		return nil
	}
	if use.Binding == binding.ID {
		help := "Used by this request: " + use.Summary
		if use.IsProblem {
			help = use.Summary
		}
		return &Marker{InEffect: true, IsProblem: use.IsProblem, Help: help}
	}
	if use.Source == "" {
		return &Marker{IsProblem: use.IsProblem, Help: use.Summary}
	}
	return &Marker{Help: "Used by this request, but the value sent comes from " + use.Source}
}

// Usage lists what a request reads.
func (w *Workspace) Usage(item Item) RequestUsage {
	w.mu.Lock()
	defer w.mu.Unlock()
	e := w.editor(item)
	if e == nil {
		return RequestUsage{Uses: map[string]Use{}, Undefined: []string{}}
	}
	return w.usage(e)
}

func (w *Workspace) usage(e *Editor) RequestUsage {
	usage := RequestUsage{Uses: map[string]Use{}, Undefined: []string{}}
	context, lookup := w.variableContext(e), w.previewLookup(w.variableCollection(e))
	for _, name := range w.preview(e).References {
		if _, seen := usage.Uses[name]; seen || slices.Contains(usage.Undefined, name) {
			continue
		}
		info := tokenInfo(name, context, lookup)
		if len(definitionsNamed(context, name)) == 0 {
			if info.Status == TokenProblem {
				usage.Undefined = append(usage.Undefined, name)
			}
			continue
		}
		use := Use{Summary: info.Summary, IsProblem: info.Status == TokenProblem}
		if d, ok := effective(context, name); ok {
			use.Binding, use.Source = d.BindingID, d.Source.String()
		}
		usage.Uses[name] = use
	}
	return usage
}

// Environment selection

// SelectEnvironment applies to the whole collection: every window and request uses it from the next Send.
func (w *Workspace) SelectEnvironment(collection model.ID, environment *model.ID) {
	defer w.changed()
	w.mu.Lock()
	defer w.mu.Unlock()
	if c := w.collection(collection); c != nil {
		w.selectEnvironment(c, environment)
	}
}

func (w *Workspace) selectEnvironment(c *Collection, environment *model.ID) {
	if environment == nil && c.ActiveEnvironment == nil || environment != nil && c.ActiveEnvironment != nil && *environment == *c.ActiveEnvironment {
		return
	}
	c.ActiveEnvironment = environment
	w.persistLocal()
}

// Bindings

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

// Environments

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
