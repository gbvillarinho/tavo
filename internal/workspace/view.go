package workspace

import (
	"net/url"
	"path"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/template"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// View is everything one window draws. The frontend holds no state of its own about requests,
// collections or variables: it reads this again after every change. What must not reach the screen is
// decided here: secret values are never included, and what Tavo reports about a send is redacted.
type View struct {
	Alert            string                `json:"alert,omitempty"`
	CollectionPrompt *CollectionPromptView `json:"collectionPrompt,omitempty"`
	VariablePrompt   *VariablePrompt       `json:"variablePrompt,omitempty"`
	Window           WindowView            `json:"window"`
	Scratch          []RequestRow          `json:"scratch"`
	Collections      []CollectionView      `json:"collections"`
	Globals          []BindingView         `json:"globals"`
	// Editor is the selected tab's, or nil with no tabs.
	Editor *EditorView `json:"editor,omitempty"`
}

type CollectionPromptView struct {
	Path         string `json:"path"`
	CanRelink    bool   `json:"canRelink"`
	ExistingName string `json:"existingName"`
	ExistingPath string `json:"existingPath"`
}

type WindowView struct {
	Tabs      []TabView `json:"tabs"`
	Selection *Item     `json:"selection,omitempty"`
	// Closing is a tab waiting for Save / Don't Save, with ClosingName.
	Closing     *Item  `json:"closing,omitempty"`
	ClosingName string `json:"closingName,omitempty"`
	CanReopen   bool   `json:"canReopen"`
}

type TabView struct {
	Item    Item   `json:"item"`
	Preview bool   `json:"preview"`
	Name    string `json:"name"`
	Method  string `json:"method"`
	Edited  bool   `json:"edited"`
}

type RequestRow struct {
	Item   Item   `json:"item"`
	Name   string `json:"name"`
	Method string `json:"method"`
	Edited bool   `json:"edited"`
}

type CollectionView struct {
	ID   model.ID `json:"id"`
	Name string   `json:"name"`
	Path string   `json:"path"`
	// Available is false while the folder can't be read; Problem then says why.
	Available         bool              `json:"available"`
	Problem           string            `json:"problem,omitempty"`
	ActiveEnvironment *model.ID         `json:"activeEnvironment,omitempty"`
	Tree              []NodeView        `json:"tree"`
	Issues            []storage.Issue   `json:"issues"`
	Variables         []BindingView     `json:"variables"`
	Environments      []EnvironmentView `json:"environments"`
	// Unsaved: some request of it has unsaved changes.
	Unsaved bool `json:"unsaved"`
}

// NodeView is a folder or request in the sidebar.
type NodeView struct {
	ID         model.ID `json:"id"`
	Name       string   `json:"name"`
	Folder     bool     `json:"folder"`
	Method     string   `json:"method,omitempty"`
	Edited     bool     `json:"edited,omitempty"`
	Restricted bool     `json:"restricted,omitempty"`
	// Path is where it is on disk, to show it in the file manager.
	Path string `json:"path"`
	// Directory is a folder's path inside the collection, for choosing where to save.
	Directory string     `json:"directory,omitempty"`
	Children  []NodeView `json:"children,omitempty"`
}

type EnvironmentView struct {
	ID                   model.ID      `json:"id"`
	Name                 string        `json:"name"`
	ConfirmBeforeSending bool          `json:"confirmBeforeSending"`
	Restriction          string        `json:"restriction,omitempty"`
	Variables            []BindingView `json:"variables"`
}

// The secret states of a BindingView.
const (
	SecretStored      = "stored"
	SecretMissing     = "missing"
	SecretUnavailable = "unavailable"
)

type BindingView struct {
	Binding model.VariableBinding `json:"binding"`
	// Override is this computer's value for a shared literal variable.
	Override      *string `json:"override,omitempty"`
	SecretState   string  `json:"secretState,omitempty"`
	SecretProblem string  `json:"secretProblem,omitempty"`
	// Marker says how the open request reads this variable.
	Marker *Marker `json:"marker,omitempty"`
}

type EditorView struct {
	Item     Item                  `json:"item"`
	Document model.RequestDocument `json:"document"`
	// URL is the URL field's text: the URL and its enabled query rows.
	URL                string    `json:"url"`
	Edited             bool      `json:"edited"`
	Restriction        string    `json:"restriction,omitempty"`
	Running            bool      `json:"running"`
	CanSend            bool      `json:"canSend"`
	File               FileState `json:"file"`
	KeepsMine          bool      `json:"keepsMine"`
	DroppedCredentials []string  `json:"droppedCredentials"`
	// VariableCollection is whose variables the request uses; for a scratch request it is chosen.
	VariableCollection *model.ID            `json:"variableCollection,omitempty"`
	SendProblems       []string             `json:"sendProblems"`
	ConfirmingSendIn   string               `json:"confirmingSendIn,omitempty"`
	SavePrompt         *SavePrompt          `json:"savePrompt,omitempty"`
	SaveSheet          bool                 `json:"saveSheet"`
	SuggestedName      string               `json:"suggestedName"`
	Tokens             map[string]TokenInfo `json:"tokens"`
	CompletionNames    []string             `json:"completionNames"`
	Result             *ResultView          `json:"result,omitempty"`
	// Previous is the last response, shown under a failure.
	Previous *ResultView `json:"previous,omitempty"`
	// Stale: the request was edited after Result.
	Stale bool `json:"stale"`
}

// ResultView is one send as the response area shows it. Every string Tavo composed is redacted; response
// headers and the body are shown as received.
type ResultView struct {
	ID          model.ID `json:"id"`
	StartedAt   string   `json:"startedAt"`
	Method      string   `json:"method"`
	URL         string   `json:"url"`
	Duration    string   `json:"duration"`
	Environment string   `json:"environment,omitempty"`
	// Failure is set when there is no response.
	Failure         *transport.Failure `json:"failure,omitempty"`
	Status          int                `json:"status,omitempty"`
	StatusText      string             `json:"statusText,omitempty"`
	Size            string             `json:"size,omitempty"`
	Protocol        string             `json:"protocol,omitempty"`
	Warnings        []string           `json:"warnings"`
	Truncated       string             `json:"truncated,omitempty"`
	HasBody         bool               `json:"hasBody"`
	ResponseHeaders []Header           `json:"responseHeaders"`
	SentHeaders     []Header           `json:"sentHeaders"`
	SentNote        string             `json:"sentNote"`
	Timeline        []TimelineRow      `json:"timeline"`
}

// TimelineRow has an empty Value when it was not measured.
type TimelineRow struct {
	Title string `json:"title"`
	Value string `json:"value"`
}

// View is what the window draws now.
func (w *Workspace) View(window model.ID) View {
	w.mu.Lock()
	defer w.mu.Unlock()
	view := View{Alert: w.alert, VariablePrompt: w.variablePrompt, Window: WindowView{Tabs: []TabView{}},
		Scratch: []RequestRow{}, Collections: []CollectionView{}}
	if p := w.collectionPrompt; p != nil {
		if existing := w.collection(p.Existing); existing != nil {
			view.CollectionPrompt = &CollectionPromptView{Path: p.Path, CanRelink: p.CanRelink, ExistingName: existing.Name(), ExistingPath: existing.Path}
		}
	}

	var selected *Editor
	var usage RequestUsage
	if s := w.window(window); s != nil {
		for _, tab := range s.Tabs {
			t := TabView{Item: tab.Item, Preview: tab.Preview, Name: "Request"}
			if e := w.editor(tab.Item); e != nil {
				t.Name, t.Method, t.Edited = e.Draft.Name, e.Draft.HTTP.Method, e.hasUnsavedChanges()
			}
			view.Window.Tabs = append(view.Window.Tabs, t)
		}
		view.Window.Selection, view.Window.CanReopen = s.Selection, len(s.closed) > 0
		if s.Closing != nil {
			if e := w.editors[*s.Closing]; e != nil {
				view.Window.Closing, view.Window.ClosingName = s.Closing, e.Draft.Name
			}
		}
		if s.Selection != nil {
			selected = w.editor(*s.Selection)
		}
	}
	if selected != nil {
		usage = w.usage(selected)
		view.Editor = w.editorView(selected)
	}

	for _, item := range w.scratch {
		e := w.editors[item]
		view.Scratch = append(view.Scratch, RequestRow{Item: item, Name: e.Draft.Name, Method: e.Draft.HTTP.Method, Edited: e.hasUnsavedChanges()})
	}
	// The open request marks variables only where it reads from: its own collection, and Global.
	var reads *Collection
	if selected != nil {
		reads = w.variableCollection(selected)
	}
	for _, c := range w.collections {
		marks := RequestUsage{}
		if c == reads {
			marks = usage
		}
		view.Collections = append(view.Collections, w.collectionView(c, marks))
	}
	view.Globals = w.bindingViews(w.globals, Scope{Kind: ScopeGlobal}, nil, usage)
	return view
}

func (w *Workspace) collectionView(c *Collection, usage RequestUsage) CollectionView {
	v := CollectionView{ID: c.ID, Name: c.Name(), Path: c.Path, Available: c.Snapshot != nil, Problem: c.Problem,
		ActiveEnvironment: c.ActiveEnvironment, Tree: []NodeView{}, Issues: []storage.Issue{}, Variables: []BindingView{}, Environments: []EnvironmentView{}}
	for item, e := range w.editors {
		if item.Collection == c.ID && e.hasUnsavedChanges() {
			v.Unsaved = true
		}
	}
	if c.Snapshot == nil {
		return v
	}
	v.Tree = w.tree(c, nil)
	v.Issues = append(v.Issues, c.Snapshot.Issues...)
	v.Variables = w.bindingViews(c.Snapshot.Manifest.Variables, Scope{Kind: ScopeCollection}, c, usage)
	for _, entry := range c.Snapshot.Environments {
		environment := EnvironmentView{ID: entry.Document.ID, Name: entry.Document.Name, ConfirmBeforeSending: entry.Document.ConfirmBeforeSending,
			Variables: w.bindingViews(entry.Document.Variables, Scope{Kind: ScopeEnvironment, Environment: entry.Document.ID}, c, usage)}
		if entry.Restriction != nil {
			environment.Restriction = entry.Restriction.String()
		}
		v.Environments = append(v.Environments, environment)
	}
	return v
}

func (w *Workspace) tree(c *Collection, parent *model.ID) []NodeView {
	nodes := []NodeView{}
	for _, node := range c.Snapshot.Children(parent) {
		if f := node.Folder; f != nil {
			id := f.ID()
			nodes = append(nodes, NodeView{ID: id, Name: f.Manifest.Name, Folder: true, Directory: f.DirectoryPath(),
				Path: filepath.Join(c.Snapshot.Root, filepath.FromSlash(f.DirectoryPath())), Children: w.tree(c, &id)})
			continue
		}
		r := node.Request
		v := NodeView{ID: r.ID(), Name: r.Document.Name, Method: r.Document.HTTP.Method, Restricted: r.Restriction != nil,
			Path: filepath.Join(c.Snapshot.Root, filepath.FromSlash(r.RelativePath))}
		if e := w.editors[Item{Collection: c.ID, Request: r.ID()}]; e != nil {
			v.Name, v.Method, v.Edited = e.Draft.Name, e.Draft.HTTP.Method, e.hasUnsavedChanges()
		}
		nodes = append(nodes, v)
	}
	return nodes
}

func (w *Workspace) bindingViews(bindings []model.VariableBinding, scope Scope, c *Collection, usage RequestUsage) []BindingView {
	views := []BindingView{}
	for _, b := range bindings {
		v := BindingView{Binding: b, Marker: usage.Marker(b)}
		if c != nil {
			if value, ok := c.Overrides[b.ID.String()]; ok {
				v.Override = &value
			}
		}
		if b.Secret {
			state := w.secretState(account(b.ID, scope.Kind == ScopeGlobal, c))
			switch {
			case state.problem != "":
				v.SecretState, v.SecretProblem = SecretUnavailable, state.problem
			case state.missing:
				v.SecretState = SecretMissing
			default:
				v.SecretState = SecretStored
			}
		}
		views = append(views, v)
	}
	return views
}

func (w *Workspace) editorView(e *Editor) *EditorView {
	v := &EditorView{Item: e.Item, Document: e.Draft.Normalized(), URL: e.urlField(), Edited: e.hasUnsavedChanges(),
		Running: e.Running, CanSend: e.canSend(), File: e.File, KeepsMine: e.KeepsMine,
		DroppedCredentials: append([]string{}, e.DroppedCredentials...), SendProblems: []string{},
		ConfirmingSendIn: e.ConfirmingSendIn, SavePrompt: e.SavePrompt, SaveSheet: e.SaveSheet,
		SuggestedName: suggestedName(e.Draft), Tokens: map[string]TokenInfo{}, Stale: e.resultIsStale()}
	if e.Restriction != nil {
		v.Restriction = e.Restriction.String()
	}
	for _, problem := range e.SendProblems {
		v.SendProblems = append(v.SendProblems, problem.Error())
	}
	c := w.variableCollection(e)
	if c != nil {
		id := c.ID
		v.VariableCollection = &id
	}
	context, lookup := w.variableContext(e), w.previewLookup(c)
	v.CompletionNames = completionNames(context)
	// Every reference written in a field is described, in rows that are not sent too.
	texts := []string{e.Draft.HTTP.URL, e.Draft.HTTP.Body.Text, v.URL}
	for _, row := range slices.Concat(e.Draft.HTTP.Query, e.Draft.HTTP.Headers) {
		texts = append(texts, row.Name, row.Value)
	}
	for _, text := range texts {
		for _, part := range template.Parse(text) {
			if part.Kind == template.Text {
				continue
			}
			name := part.Value
			if part.Kind == template.Dynamic {
				name = "$" + name
			}
			if _, ok := v.Tokens[name]; !ok {
				v.Tokens[name] = tokenInfo(name, context, lookup)
			}
		}
	}
	if e.LastResult != nil {
		v.Result = resultView(e.LastResult)
		if e.LastResult.Execution.Failure != nil && e.LastResponse != nil {
			v.Previous = resultView(e.LastResponse)
		}
	}
	return v
}

// suggestedName is what saving a scratch request proposes: the last path segment of its URL, if any.
func suggestedName(d model.RequestDocument) string {
	if d.Name != "Untitled Request" {
		return d.Name
	}
	text, _, _ := strings.Cut(d.HTTP.URL, "?")
	if parsed, err := url.Parse(text); err == nil && parsed.Path != "" {
		if base := path.Base(parsed.Path); base != "/" && base != "." {
			return base
		}
	}
	return d.Name
}

func resultView(r *Result) *ResultView {
	x, redact := r.Execution, r.Resolution.Redact
	target := x.URL
	if target == "" {
		target = x.Request.URL
	}
	v := &ResultView{ID: x.ID, StartedAt: x.StartedAt.Local().Format("Jan 2, 2006 at 3:04:05 PM"), Method: x.Request.Method,
		URL: redact(target), Duration: transport.FormatDuration(x.Duration), Environment: r.Environment,
		Warnings: []string{}, ResponseHeaders: []Header{}, SentHeaders: []Header{}, Timeline: []TimelineRow{}}
	if f := x.Failure; f != nil {
		v.Failure = &transport.Failure{Category: f.Category, Title: f.Title, Message: redact(f.Message)}
	}
	for _, warning := range slices.Concat(r.Resolution.Warnings, x.Warnings) {
		v.Warnings = append(v.Warnings, redact(warning))
	}
	response := x.Response
	if response == nil {
		return v
	}
	v.Status, v.StatusText = response.StatusCode, strings.TrimSpace(strconv.Itoa(response.StatusCode)+" "+response.Reason)
	v.Size = transport.FormatByteCount(int64(len(response.Body)))
	v.HasBody = len(response.Body) > 0
	if t := response.Truncation; t != nil {
		v.Truncated = "Only the first " + transport.FormatByteCount(int64(t.Limit)) + " were received; reading stopped at the size limit."
	}
	for _, h := range response.Headers {
		v.ResponseHeaders = append(v.ResponseHeaders, header(h.Name, h.Value))
	}
	sent, note := x.ConfiguredHeaders, "As configured; nothing was sent."
	m := x.Metrics
	if m != nil {
		v.Protocol = m.Protocol
		sent, note = m.SentHeaders, "As written to the connection, including fields added automatically, such as Host, User-Agent and Accept-Encoding."
	}
	// What was sent can hold secret values from variables: they are redacted, not just hidden.
	for _, h := range sent {
		v.SentHeaders = append(v.SentHeaders, header(h.Name, redact(h.Value)))
	}
	v.SentNote = note

	row := func(title, value string) { v.Timeline = append(v.Timeline, TimelineRow{title, value}) }
	environment := r.Environment
	if environment == "" {
		environment = "None"
	}
	row("Started", v.StartedAt)
	row("Environment", environment)
	row("URL", redact(x.URL))
	for i, redirect := range x.Redirects {
		text := strconv.Itoa(redirect.StatusCode) + " → " + redirect.Method + " " + redact(redirect.To)
		if len(redirect.RemovedHeaders) > 0 {
			text += " (removed " + strings.Join(redirect.RemovedHeaders, ", ") + ")"
		}
		row("Redirect "+strconv.Itoa(i+1), text)
	}
	if m == nil {
		m = &transport.Metrics{}
	}
	row("Remote address", m.RemoteAddress)
	row("Protocol", m.Protocol)
	row("TLS", m.TLSVersion)
	reused := ""
	if x.Metrics != nil {
		reused = "No"
		if m.ReusedConnection {
			reused = "Yes"
		}
	}
	row("Reused connection", reused)
	row("DNS lookup", phase(m.DNSLookup))
	row("Connect", phase(m.Connect))
	row("TLS handshake", phase(m.TLSHandshake))
	row("Waiting (first byte)", phase(m.TimeToFirstByte))
	row("Download", phase(m.Download))
	row("Total", phase(&x.Duration))
	received := ""
	if x.Metrics != nil {
		received = strconv.FormatInt(m.ResponseBodyBytes, 10) + " bytes transferred, " + strconv.FormatInt(m.ResponseBodyBytesDecoded, 10) + " decoded"
	}
	row("Received body", received)
	return v
}

// phase is a timeline duration with one decimal, or "" when it was not measured.
func phase(d *time.Duration) string {
	switch {
	case d == nil:
		return ""
	case *d < time.Second:
		return strconv.FormatFloat(float64(*d)/float64(time.Millisecond), 'f', 1, 64) + "ms"
	}
	return strconv.FormatFloat(d.Seconds(), 'f', 1, 64) + "s"
}

// ResponseBody is the response of one of the editor's results as text, for the body view.
func (w *Workspace) ResponseBody(item Item, result model.ID, pretty bool) BodyPreview {
	return PreviewBody(w.responseBytes(item, result), pretty)
}

// ResponseText is a received body to copy; ok is false when it is not UTF-8 text.
func (w *Workspace) ResponseText(item Item, result model.ID) (text string, ok bool) {
	body := w.responseBytes(item, result)
	return string(body), len(body) > 0 && utf8.Valid(body)
}

func (w *Workspace) responseBytes(item Item, result model.ID) []byte {
	w.mu.Lock()
	defer w.mu.Unlock()
	if e := w.editors[item]; e != nil {
		for _, r := range []*Result{e.LastResult, e.LastResponse} {
			if r != nil && r.Execution.ID == result && r.Execution.Response != nil {
				return r.Execution.Response.Body
			}
		}
	}
	return nil
}
