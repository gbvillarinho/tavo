package desktop

import (
	"context"
	"errors"

	"github.com/egoist/mygo"
	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/workspace"
)

// The services the pages call. They only connect the pages to the workspace, which holds the state and
// the rules, and to native dialogs, the clipboard and the file manager.

// Session is one window's tabs and what it draws.
type Session struct{ a *app }

func (s *Session) View(window model.ID) workspace.View { return s.a.ws.View(window) }
func (s *Session) Open(window model.ID, item workspace.Item, preview bool) {
	s.a.ws.Open(window, item, preview)
}
func (s *Session) NewTab(window model.ID)                     { s.a.ws.NewTab(window) }
func (s *Session) Pin(window model.ID, item workspace.Item)   { s.a.ws.Pin(window, item) }
func (s *Session) Close(window model.ID, item workspace.Item) { s.a.ws.RequestClose(window, item) }
func (s *Session) CancelClose(window model.ID)                { s.a.ws.CancelClose(window) }
func (s *Session) DiscardAndClose(window model.ID, item workspace.Item) {
	s.a.ws.DiscardAndClose(window, item)
}
func (s *Session) SaveAndClose(window model.ID, item workspace.Item) {
	s.a.ws.SaveAndClose(window, item)
}
func (s *Session) CloseOthers(window model.ID, item workspace.Item) {
	s.a.ws.CloseOtherTabs(window, item)
}
func (s *Session) SelectAdjacent(window model.ID, offset int) {
	s.a.ws.SelectAdjacentTab(window, offset)
}
func (s *Session) Reopen(window model.ID)   { s.a.ws.ReopenClosedTab(window) }
func (s *Session) DismissAlert()            { s.a.ws.DismissAlert() }
func (s *Session) DismissCollectionPrompt() { s.a.ws.DismissCollectionPrompt() }
func (s *Session) Alert(message string)     { s.a.ws.Alert(message) }

// Library is the collections in the sidebar and their folders and requests.
type Library struct{ a *app }

// openFirst shows the first request of a collection just added.
func (l *Library) openFirst(window, collection model.ID) {
	for _, c := range l.a.ws.View(window).Collections {
		if c.ID != collection {
			continue
		}
		if id, ok := firstRequest(c.Tree); ok {
			l.a.ws.Open(window, workspace.Item{Collection: collection, Request: id}, true)
		}
	}
}

func firstRequest(nodes []workspace.NodeView) (model.ID, bool) {
	for _, n := range nodes {
		if !n.Folder {
			return n.ID, true
		}
		if id, ok := firstRequest(n.Children); ok {
			return id, true
		}
	}
	return model.ID{}, false
}

// Open asks for a collection folder and adds it.
func (l *Library) Open(ctx context.Context, window model.ID) error {
	paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: mygo.CallerWindow(ctx), Directory: true,
		Message: "Choose a Tavo collection folder (it contains collection.json).", ButtonLabel: "Open"})
	if err != nil || len(paths) == 0 {
		return err
	}
	l.Add(window, paths[0], "")
	return nil
}

// Add adds a collection folder; identity answers a CollectionPrompt.
func (l *Library) Add(window model.ID, path, identity string) {
	if id, ok := l.a.ws.AddCollection(path, identity); ok {
		l.openFirst(window, id)
	}
}

// DefaultLocation is where new and imported collections go unless the user chooses elsewhere. It may not
// exist yet.
func (l *Library) DefaultLocation() (string, error) { return defaultLocation() }

func (l *Library) NameProblem(name string) string { return workspace.CollectionNameError(name) }

// Create makes a new collection folder name inside parent.
func (l *Library) Create(name, parent string, isDefault bool) (model.ID, error) {
	return l.create(name, parent, isDefault)
}

func (l *Library) Remove(collection model.ID)            { l.a.ws.RemoveCollection(collection) }
func (l *Library) RemoveScratch(item workspace.Item)     { l.a.ws.RemoveScratch(item) }
func (l *Library) Refresh(collection model.ID)           { l.a.ws.Refresh(collection) }
func (l *Library) Duplicate(collection, id model.ID)     { l.a.ws.Duplicate(collection, id) }
func (l *Library) UnsavedIn(collection, id model.ID) int { return l.a.ws.UnsavedIn(collection, id) }
func (l *Library) Delete(collection, id model.ID)        { l.a.ws.Delete(collection, id) }
func (l *Library) CreateRequest(window, collection model.ID, parent *model.ID) {
	l.a.ws.CreateRequest(window, collection, parent)
}
func (l *Library) CreateFolder(collection model.ID, name string, parent *model.ID) {
	l.a.ws.CreateFolder(collection, name, parent)
}
func (l *Library) RenameCollection(collection model.ID, name string) {
	l.a.ws.RenameCollection(collection, name)
}
func (l *Library) RenameFolder(collection, folder model.ID, name string) {
	l.a.ws.RenameFolder(collection, folder, name)
}
func (l *Library) RenameRequest(collection, request model.ID, name string) {
	l.a.ws.RenameRequest(collection, request, name)
}
func (l *Library) Move(collection, id model.ID, parent *model.ID, index int) {
	l.a.ws.Move(collection, id, parent, index)
}

// Requests are the open request editors.
type Requests struct{ a *app }

func (r *Requests) Edit(item workspace.Item, request model.HTTPRequest) {
	r.a.ws.EditRequest(item, request)
}
func (r *Requests) SetURL(item workspace.Item, text string) { r.a.ws.SetDisplayURL(item, text) }
func (r *Requests) SetVariableCollection(item workspace.Item, collection *model.ID) {
	r.a.ws.SetVariableCollection(item, collection)
}
func (r *Requests) Send(item workspace.Item, confirmed bool) { r.a.ws.Send(item, confirmed) }
func (r *Requests) Cancel(item workspace.Item)               { r.a.ws.Cancel(item) }
func (r *Requests) DismissSendConfirmation(item workspace.Item) {
	r.a.ws.DismissSendConfirmation(item)
}
func (r *Requests) DismissSendProblems(item workspace.Item) { r.a.ws.DismissSendProblems(item) }
func (r *Requests) KeepMine(item workspace.Item)            { r.a.ws.KeepMine(item) }
func (r *Requests) DismissDroppedCredentials(item workspace.Item) {
	r.a.ws.DismissDroppedCredentials(item)
}
func (r *Requests) ReloadFromDisk(item workspace.Item)    { r.a.ws.ReloadFromDisk(item) }
func (r *Requests) Save(item workspace.Item)              { r.a.ws.Save(item) }
func (r *Requests) DismissSavePrompt(item workspace.Item) { r.a.ws.DismissSavePrompt(item) }
func (r *Requests) SaveTo(item workspace.Item, name string, collection model.ID, folder *model.ID) {
	r.a.ws.SaveTo(item, name, collection, folder)
}
func (r *Requests) Commit(item workspace.Item, pending workspace.PendingSave, options workspace.CommitOptions) {
	r.a.ws.Commit(item, pending, options)
}

// opened shows the request a save created.
func (r *Requests) opened(window model.ID, item workspace.Item, ok bool) {
	if ok {
		r.a.ws.Open(window, item, false)
	}
}
func (r *Requests) SaveAsCopy(window model.ID, item workspace.Item, pending workspace.PendingSave) {
	created, ok := r.a.ws.SaveAsCopy(item, pending)
	r.opened(window, created, ok)
}
func (r *Requests) SaveMineAsCopy(window model.ID, item workspace.Item) {
	created, ok := r.a.ws.SaveMineAsCopy(item)
	r.opened(window, created, ok)
}
func (r *Requests) StoreCredentialsAsSecrets(window model.ID, item workspace.Item, pending workspace.PendingSave) {
	created, ok := r.a.ws.StoreCredentialsAsSecrets(item, pending)
	r.opened(window, created, ok)
}

type Pasted struct {
	// Handled: the text was a curl command; otherwise paste it as text.
	Handled bool `json:"handled"`
	// Previous is the request it replaced, to undo.
	Previous *model.HTTPRequest `json:"previous,omitempty"`
}

func (r *Requests) PasteCurl(ctx context.Context, item workspace.Item, text string) Pasted {
	previous, handled := r.a.ws.PasteCurl(ctx, item, text)
	return Pasted{handled, previous}
}

func (r *Requests) ResponseBody(item workspace.Item, result model.ID, pretty bool) workspace.BodyPreview {
	return r.a.ws.ResponseBody(item, result, pretty)
}

// CopyResponse puts the received body on the clipboard; false when it is not UTF-8 text.
func (r *Requests) CopyResponse(item workspace.Item, result model.ID) bool {
	text, ok := r.a.ws.ResponseText(item, result)
	if ok {
		mygo.Clipboard.WriteText(text)
	}
	return ok
}

func (r *Requests) Snippet(item workspace.Item, format transport.SnippetFormat, includingSecrets bool) workspace.Snippet {
	return r.a.ws.Snippet(item, format, includingSecrets)
}

// Variables are environments, variables and secrets.
type Variables struct{ a *app }

func (v *Variables) SelectEnvironment(collection model.ID, environment *model.ID) {
	v.a.ws.SelectEnvironment(collection, environment)
}
func (v *Variables) Save(scope workspace.Scope, collection model.ID, bindings []model.VariableBinding) bool {
	return v.a.ws.SaveBindings(scope, collection, bindings, workspace.AskCredentials)
}
func (v *Variables) MakeSecret(scope workspace.Scope, collection model.ID, bindings []model.VariableBinding, ids []model.ID) bool {
	return v.a.ws.MakeSecret(scope, collection, bindings, ids)
}
func (v *Variables) MakePlain(scope workspace.Scope, collection, binding model.ID) {
	v.a.ws.MakePlain(scope, collection, binding)
}
func (v *Variables) Delete(scope workspace.Scope, collection, binding model.ID) {
	v.a.ws.DeleteBinding(scope, collection, binding)
}
func (v *Variables) SetSecretValue(scope workspace.Scope, collection, binding model.ID, value string) {
	v.a.ws.SetSecretValue(scope, collection, binding, value)
}
func (v *Variables) SetOverride(collection model.ID, binding model.VariableBinding, value *string) {
	v.a.ws.SetOverride(collection, binding, value, workspace.AskCredentials)
}
func (v *Variables) AnswerPrompt(answer string) { v.a.ws.AnswerVariablePrompt(answer) }

type Revealed struct {
	Value string `json:"value"`
	Found bool   `json:"found"`
}

// Reveal reads one secret value because the user asked to see it.
func (v *Variables) Reveal(global bool, collection, binding model.ID) (Revealed, error) {
	value, found, err := v.a.ws.Reveal(global, collection, binding)
	return Revealed{value, found}, err
}
func (v *Variables) Reference(item workspace.Item, name string) workspace.Reference {
	return v.a.ws.ReferenceDetails(item, name)
}
func (v *Variables) SetValue(item workspace.Item, source workspace.EditableSource, value string) bool {
	return v.a.ws.SetValue(item, source, value)
}
func (v *Variables) Create(scope workspace.Scope, collection model.ID, name, value string, secret bool) bool {
	return v.a.ws.CreateVariable(scope, collection, name, value, secret)
}
func (v *Variables) CreateEnvironment(collection model.ID, name string) *model.ID {
	if id, ok := v.a.ws.CreateEnvironment(collection, name, nil); ok {
		return &id
	}
	return nil
}
func (v *Variables) CreateEnvironmentFrom(collection, source model.ID, name string) *model.ID {
	if id, ok := v.a.ws.CreateEnvironmentFrom(collection, source, name); ok {
		return &id
	}
	return nil
}
func (v *Variables) DuplicateEnvironment(collection, environment model.ID, copySecretValues bool) {
	v.a.ws.DuplicateEnvironment(collection, environment, copySecretValues)
}
func (v *Variables) UpdateEnvironment(collection, environment model.ID, name string, confirmBeforeSending bool) {
	v.a.ws.UpdateEnvironment(collection, environment, name, confirmBeforeSending)
}
func (v *Variables) AffectedByDeleting(collection, environment model.ID) []string {
	return v.a.ws.RequestsAffectedByDeleting(collection, environment)
}
func (v *Variables) DeleteEnvironment(collection, environment model.ID) {
	v.a.ws.DeleteEnvironment(collection, environment)
}
func (v *Variables) MoveEnvironment(collection, environment model.ID, index int) {
	v.a.ws.MoveEnvironment(collection, environment, index)
}

func (v *Variables) Parse(text string) ([]workspace.ImportRow, error) {
	return workspace.ParseVariables(text)
}

// ChooseFile reads a .env or JSON file to import; "" when canceled.
func (v *Variables) ChooseFile(ctx context.Context) (string, error) {
	paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: mygo.CallerWindow(ctx), ShowHiddenFiles: true,
		Message: "Choose a .env file or a JSON file with name/value pairs."})
	if err != nil || len(paths) == 0 {
		return "", err
	}
	return workspace.ReadVariablesFile(paths[0])
}

func (v *Variables) Import(scope workspace.Scope, collection model.ID, rows []workspace.ImportRow) bool {
	return v.a.ws.ImportVariables(scope, collection, rows)
}

// Interchange is the import and export sheets.
type Interchange struct{ a *app }

// ChooseSource asks what to import; nil when canceled.
func (i *Interchange) ChooseSource(ctx context.Context) (*interchange.ImportSource, error) {
	parent := mygo.CallerWindow(ctx)
	// The open dialog picks either files or folders, so ask which first.
	answer, err := mygo.Dialog.Message(mygo.MessageOptions{Parent: parent, Type: mygo.MessageQuestion,
		Message: "Import from a file or a folder?",
		Detail:  "Postman, Insomnia, OpenAPI, HAR and variable files are single files. Bruno and Tavo collections are folders.",
		Buttons: []string{"Choose File…", "Choose Folder…", "Cancel"}})
	if err != nil || answer.Button < 0 || answer.Button > 1 {
		return nil, err
	}
	paths, err := mygo.Dialog.Open(mygo.OpenDialogOptions{Parent: parent, Directory: answer.Button == 1, ShowHiddenFiles: true, ButtonLabel: "Import"})
	if err != nil || len(paths) == 0 {
		return nil, err
	}
	return &interchange.ImportSource{Path: paths[0]}, nil
}

// ClipboardSource is the clipboard's text; nil when it has none.
func (i *Interchange) ClipboardSource() *interchange.ImportSource {
	if text := mygo.Clipboard.ReadText(); text != "" {
		return &interchange.ImportSource{Text: text, Name: "Clipboard"}
	}
	return nil
}

func (i *Interchange) PreviewImport(ctx context.Context, sheet string, request workspace.ImportRequest) (workspace.ImportPreview, error) {
	return i.a.ws.PreviewImport(ctx, sheet, request)
}
func (i *Interchange) CommitImport(ctx context.Context, sheet, name, parent string, createParent bool) (workspace.ImportResult, error) {
	return i.a.ws.CommitImport(ctx, sheet, name, parent, createParent)
}
func (i *Interchange) ExportFormats(scope interchange.Scope) []workspace.ExportFormatChoice {
	return workspace.ExportFormats(scope)
}
func (i *Interchange) PreviewExport(sheet string, request workspace.ExportRequest) workspace.ExportPreview {
	return i.a.ws.PreviewExport(sheet, request)
}
func (i *Interchange) CopyExport(sheet string) error {
	text, err := i.a.ws.ExportText(sheet)
	if err == nil {
		mygo.Clipboard.WriteText(text)
	}
	return err
}

// PublishExport asks where, writes the previewed export and returns its path; "" when canceled.
func (i *Interchange) PublishExport(ctx context.Context, sheet, suggestedName string, directory bool) (string, error) {
	message := "Export creates a new file, or replaces the file you confirm."
	if directory {
		message = "Export creates a new folder. An existing folder is never replaced."
	}
	destination, err := mygo.Dialog.Save(mygo.SaveDialogOptions{Parent: mygo.CallerWindow(ctx), DefaultPath: suggestedName,
		Message: message, CreateDirectories: true})
	if err != nil || destination == "" {
		return "", err
	}
	published, err := i.a.ws.PublishExport(ctx, sheet, destination)
	if errors.Is(err, context.Canceled) {
		return "", nil
	}
	return published, err
}

func (i *Interchange) Discard(sheet string) { i.a.ws.DiscardSheet(sheet) }
