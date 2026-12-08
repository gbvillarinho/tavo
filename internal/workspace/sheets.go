package workspace

import (
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// The import, export and copy sheets. A preview keeps its plan here, under a key the sheet chooses, so
// what is written or copied is exactly what was reviewed, and findings that block it are enforced in Go.

// FindingView is one thing to know before an import or export.
type FindingView struct {
	Severity interchange.Severity `json:"severity"`
	Label    string               `json:"label"`
	Field    string               `json:"field,omitempty"`
	Message  string               `json:"message"`
	// Blocking: it stops the operation as currently chosen.
	Blocking bool `json:"blocking"`
}

func findingViews(findings, blockers []interchange.Finding) []FindingView {
	views := []FindingView{}
	for _, f := range findings {
		v := FindingView{Severity: f.Severity, Label: f.Entity.Label(), Field: f.Field, Message: f.Message,
			Blocking: slices.Contains(blockers, f)}
		if v.Blocking && f.Remedy != "" {
			v.Message += " " + f.Remedy
		}
		views = append(views, v)
	}
	return views
}

func counted(n int, word string) string {
	if n != 1 {
		word += "s"
	}
	return strconv.Itoa(n) + " " + word
}

// Import

type ImportRequest struct {
	Source interchange.ImportSource `json:"source"`
	// Credentials is interchange.CredentialsAsSecrets or CredentialsPlainText.
	Credentials string `json:"credentials"`
	// Collection is the open collection to import into; nil for a new one.
	Collection *model.ID `json:"collection,omitempty"`
	// Variables is what to do with collection variables of the same name.
	Variables         string `json:"variables"`
	AcceptDifferences bool   `json:"acceptDifferences"`
}

type ImportPreview struct {
	FormatTitle    string                 `json:"formatTitle"`
	Summary        string                 `json:"summary"`
	Findings       []FindingView          `json:"findings"`
	HasCredentials bool                   `json:"hasCredentials"`
	HasLossy       bool                   `json:"hasLossy"`
	Blocked        bool                   `json:"blocked"`
	SuggestedName  string                 `json:"suggestedName"`
	Conflicts      []interchange.Conflict `json:"conflicts"`
}

type importSession struct {
	plan    *interchange.ImportPlan
	request ImportRequest
}

func importBlockers(plan *interchange.ImportPlan, accept bool) []interchange.Finding {
	blockers := plan.Blockers()
	for _, f := range plan.Findings {
		if f.Severity == interchange.Lossy && !accept {
			blockers = append(blockers, f)
		}
	}
	return blockers
}

func importSummary(s interchange.ImportSummary) string {
	parts := []string{counted(s.Requests, "request"), counted(s.Folders, "folder"), counted(s.Environments, "environment"), counted(s.Variables, "variable")}
	if s.Secrets > 0 {
		parts = append(parts, strconv.Itoa(s.Secrets)+" secret")
	}
	return strings.Join(parts, ", ")
}

// PreviewImport reads the source and describes what importing it would create. Nothing is written.
func (w *Workspace) PreviewImport(ctx context.Context, sheet string, request ImportRequest) (ImportPreview, error) {
	var taken []string
	w.mu.Lock()
	var target *Collection
	if request.Collection != nil {
		target = w.collection(*request.Collection)
	}
	if target != nil && target.Snapshot != nil {
		for _, b := range target.Snapshot.Manifest.Variables {
			taken = append(taken, b.Name)
		}
	}
	w.mu.Unlock()
	plan, err := interchange.PlanImport(ctx, request.Source, interchange.ImportOptions{Credentials: request.Credentials, TakenVariableNames: taken})
	w.mu.Lock()
	defer w.mu.Unlock()
	if err != nil {
		delete(w.imports, sheet)
		return ImportPreview{}, err
	}
	w.imports[sheet] = &importSession{plan, request}
	preview := ImportPreview{FormatTitle: plan.FormatTitle, Summary: importSummary(plan.Summary()),
		Findings: findingViews(plan.Findings, importBlockers(plan, request.AcceptDifferences)), HasCredentials: plan.HasCredentials,
		Blocked: len(importBlockers(plan, request.AcceptDifferences)) > 0, SuggestedName: plan.Content.Manifest.Name,
		Conflicts: []interchange.Conflict{},
		HasLossy:  slices.ContainsFunc(plan.Findings, func(f interchange.Finding) bool { return f.Severity == interchange.Lossy })}
	if target != nil && target.Snapshot != nil {
		preview.Conflicts = append(preview.Conflicts, plan.Prepare(*target.Snapshot, nil, request.Variables).Conflicts...)
	}
	return preview, nil
}

// ImportResult says what an import did; Warning is set when something could not be completed.
type ImportResult struct {
	Message string `json:"message"`
	Warning string `json:"warning,omitempty"`
}

// CommitImport writes the previewed import: into the open collection it was previewed for, or as a new
// collection name inside parent.
func (w *Workspace) CommitImport(ctx context.Context, sheet, name, parent string, createParent bool) (ImportResult, error) {
	w.mu.Lock()
	session := w.imports[sheet]
	var prepared *interchange.PreparedImport
	targetName := ""
	if session != nil && session.request.Collection != nil {
		if c := w.collection(*session.request.Collection); c != nil && c.Snapshot != nil {
			prepared, targetName = session.plan.Prepare(*c.Snapshot, nil, session.request.Variables), c.Name()
		}
	}
	w.mu.Unlock()
	if session == nil {
		return ImportResult{}, errors.New("The preview is no longer available. Choose the import again.")
	}
	if blockers := importBlockers(session.plan, session.request.AcceptDifferences); len(blockers) > 0 {
		return ImportResult{}, errors.New("Not imported: " + blockers[0].Message)
	}
	summary := importSummary(session.plan.Summary())
	var result ImportResult
	var err error
	if session.request.Collection == nil {
		name = strings.TrimSpace(name)
		if problem := CollectionNameError(name); problem != "" {
			return ImportResult{}, errors.New(problem)
		}
		_, err = w.ImportAsNewCollection(ctx, session.plan, name, parent, createParent)
		result.Message = "Imported “" + name + "”: " + summary
	} else {
		if prepared == nil {
			return ImportResult{}, errors.New("The collection is no longer open.")
		}
		_, err = w.ImportIntoCollection(ctx, prepared, *session.request.Collection)
		result.Message = "Imported into “" + targetName + "”: " + summary
	}
	if incomplete, ok := errors.AsType[*IncompleteImport](err); ok {
		result.Warning, err = incomplete.Error(), nil
	}
	if err != nil {
		return ImportResult{}, err
	}
	w.DiscardSheet(sheet)
	return result, nil
}

// IncompleteImport means the files were written but some secret values were not stored.
type IncompleteImport struct{ message string }

func (e *IncompleteImport) Error() string { return e.message }

// DiscardSheet forgets a sheet's preview.
func (w *Workspace) DiscardSheet(sheet string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	delete(w.imports, sheet)
	delete(w.exports, sheet)
}

// Export

type ExportRequest struct {
	Collection model.ID                 `json:"collection"`
	Scope      interchange.Scope        `json:"scope"`
	Format     interchange.ExportFormat `json:"format"`
	// Environments go with a collection, folder or request export in the formats other than cURL.
	Environments []model.ID `json:"environments"`
	// ResolveShared substitutes shared values into a cURL command, with CurlEnvironment if given.
	ResolveShared     bool      `json:"resolveShared"`
	CurlEnvironment   *model.ID `json:"curlEnvironment,omitempty"`
	Redact            bool      `json:"redact"`
	AcceptDifferences bool      `json:"acceptDifferences"`
}

type ExportFormatChoice struct {
	Value interchange.ExportFormat `json:"value"`
	Title string                   `json:"title"`
}

type ExportPreview struct {
	Formats     []ExportFormatChoice `json:"formats"`
	Summary     string               `json:"summary"`
	Findings    []FindingView        `json:"findings"`
	HasSecurity bool                 `json:"hasSecurity"`
	HasLossy    bool                 `json:"hasLossy"`
	Blocked     bool                 `json:"blocked"`
	// Edited counts requests with unsaved changes, which the export leaves out.
	Edited        int    `json:"edited"`
	SuggestedName string `json:"suggestedName"`
	// Directory: the export is a new folder.
	Directory bool `json:"directory"`
	// Problem is why there is no preview.
	Problem string `json:"problem,omitempty"`
}

type exportSession struct {
	plan   *interchange.ExportPlan
	accept bool
}

// ExportFormats are the formats that can write scope.
func ExportFormats(scope interchange.Scope) []ExportFormatChoice {
	formats := []ExportFormatChoice{}
	for _, f := range interchange.AvailableFormats(scope) {
		formats = append(formats, ExportFormatChoice{f, f.Title()})
	}
	return formats
}

func exportSummary(s interchange.ExportSummary) string {
	var parts []string
	if s.Requests > 0 || s.Folders > 0 {
		parts = append(parts, counted(s.Requests, "request"), counted(s.Folders, "folder"))
	}
	text := strings.Join(append(parts, counted(s.Environments, "environment")), ", ")
	if s.ContextFolders > 0 {
		text += " (+" + counted(s.ContextFolders, "ancestor folder") + " as context)"
	}
	return text
}

// PreviewExport reads the saved files and builds the exact output. Nothing is written.
func (w *Workspace) PreviewExport(sheet string, request ExportRequest) ExportPreview {
	preview := ExportPreview{Formats: ExportFormats(request.Scope), Findings: []FindingView{},
		Edited: w.EditedRequestCount(request.Collection, request.Scope)}
	var inclusion *interchange.Inclusion
	switch {
	case request.Scope.Kind == interchange.ScopeEnvironments:
	case request.Format == interchange.ExportCurl:
		inclusion = &interchange.Inclusion{Mode: interchange.IncludeOnly}
		if request.ResolveShared && request.CurlEnvironment != nil {
			inclusion.IDs = []model.ID{*request.CurlEnvironment}
		}
	default:
		inclusion = &interchange.Inclusion{Mode: interchange.IncludeOnly, IDs: request.Environments}
	}
	options := interchange.ExportOptions{Redact: request.Redact, Curl: interchange.CurlValues{Shared: request.ResolveShared}}
	if request.ResolveShared {
		options.Curl.Environment = request.CurlEnvironment
	}
	plan, err := w.PlanExport(request.Collection, request.Scope, inclusion, request.Format, options)
	w.mu.Lock()
	defer w.mu.Unlock()
	if err != nil {
		delete(w.exports, sheet)
		preview.Problem, preview.Blocked = err.Error(), true
		return preview
	}
	w.exports[sheet] = &exportSession{plan, request.AcceptDifferences}
	blockers := plan.Blockers(request.AcceptDifferences)
	preview.Summary, preview.Findings = exportSummary(plan.Summary), findingViews(plan.Findings, blockers)
	preview.Blocked, preview.SuggestedName = len(blockers) > 0, plan.Artifact.SuggestedName
	preview.Directory = plan.Artifact.Layout == interchange.LayoutDirectory
	for _, f := range plan.Findings {
		preview.HasSecurity = preview.HasSecurity || f.Severity == interchange.Security
		preview.HasLossy = preview.HasLossy || f.Severity == interchange.Lossy
	}
	return preview
}

func (w *Workspace) exportSession(sheet string) (*exportSession, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if session := w.exports[sheet]; session != nil {
		return session, nil
	}
	return nil, errors.New("The preview is no longer available.")
}

// ExportText is a cURL export to put on the clipboard.
func (w *Workspace) ExportText(sheet string) (string, error) {
	session, err := w.exportSession(sheet)
	if err != nil {
		return "", err
	}
	if blockers := session.plan.Blockers(session.accept); len(blockers) > 0 {
		return "", errors.New("Not copied: " + blockers[0].Message)
	}
	text, ok := session.plan.Artifact.Text()
	if !ok {
		return "", errors.New("This export is not text.")
	}
	return strings.TrimSuffix(text, "\n"), nil
}

// PublishExport writes the previewed export where the user chose. A save dialog has already asked before
// replacing a file, which is then replaced only as it is now; a folder is never replaced.
func (w *Workspace) PublishExport(ctx context.Context, sheet, destination string) (string, error) {
	session, err := w.exportSession(sheet)
	if err != nil {
		return "", err
	}
	options := interchange.PublishOptions{AllowLossy: session.accept}
	name := "“" + filepath.Base(destination) + "”"
	switch d := interchange.Inspect(destination); {
	case d.Kind == interchange.DestinationFile && session.plan.Artifact.Layout == interchange.LayoutFile:
		options.Replacing = d.Fingerprint
	case d.Kind == interchange.DestinationFile || d.Kind == interchange.DestinationDirectory:
		return "", errors.New(name + " already exists, and Tavo never replaces a folder or puts a folder in place of a file. Choose another name.")
	case d.Kind == interchange.DestinationUnusable:
		return "", errors.New(name + " can't be used: " + d.Reason)
	}
	return interchange.Publish(ctx, session.plan, destination, options)
}

// Copy as command

type Snippet struct {
	Text        string   `json:"text"`
	UsesSecrets bool     `json:"usesSecrets"`
	Problems    []string `json:"problems"`
}

// Snippet is the request as a cURL or HTTPie command.
func (w *Workspace) Snippet(item Item, format transport.SnippetFormat, includingSecrets bool) Snippet {
	request, usesSecrets, problems := w.SnippetRequest(item, includingSecrets)
	s := Snippet{Text: transport.Snippet(request, format), UsesSecrets: usesSecrets, Problems: []string{}}
	for _, p := range problems {
		s.Problems = append(s.Problems, p.Error()+" It's left as written.")
	}
	return s
}

// ReadVariablesFile reads a .env or JSON file chosen for importing variables.
func ReadVariablesFile(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", errors.New("The file could not be read: " + err.Error())
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, 1<<20+1))
	switch {
	case err != nil:
		return "", errors.New("The file could not be read: " + err.Error())
	case len(data) > 1<<20:
		return "", errors.New("The file is larger than 1 MB.")
	case !utf8.Valid(data):
		return "", errors.New("The file could not be read as UTF-8 text.")
	}
	return string(data), nil
}
