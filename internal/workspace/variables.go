package workspace

import (
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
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
