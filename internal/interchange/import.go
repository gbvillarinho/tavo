package interchange

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/variables"
)

// ImportFormat is a source format (IO-01). Detection reads content, never the file extension alone.
type ImportFormat string

const (
	ImportTavo               ImportFormat = "tavo"
	ImportTavoEnvironment    ImportFormat = "tavoEnvironment"
	ImportPostman            ImportFormat = "postman"
	ImportPostmanEnvironment ImportFormat = "postmanEnvironment"
	ImportBruno              ImportFormat = "bruno"
	ImportInsomnia           ImportFormat = "insomnia"
	ImportOpenAPI            ImportFormat = "openAPI"
	ImportHAR                ImportFormat = "har"
	ImportCurl               ImportFormat = "curl"
	ImportVariables          ImportFormat = "variables"
)

// IsEnvironmentOnly says the import holds environments only, so it can only go into an existing collection.
func (f ImportFormat) IsEnvironmentOnly() bool {
	return f == ImportTavoEnvironment || f == ImportPostmanEnvironment || f == ImportVariables
}

// ImportSource is where imported content comes from. Nothing is ever written to it.
type ImportSource struct {
	// Path is a file or a collection directory chosen by the user. Empty for pasted or piped text.
	Path string `json:"path"`
	Text string `json:"text"`
	// Name labels the result of pasted text (for example the clipboard).
	Name string `json:"name"`
}

// What to do with values recognized as credentials. Recognition is a heuristic (names and known token
// shapes); it can't prove that a value is not a credential.
const (
	// CredentialsAsSecrets turns them into secret variables whose values go to the credential store, never
	// to files. Ones that can't become a reference (inside bodies or URLs) are left out.
	CredentialsAsSecrets = "secrets"
	// CredentialsPlainText writes everything to the collection files as imported.
	CredentialsPlainText = "plainText"
)

type ImportOptions struct {
	// Credentials is CredentialsAsSecrets (the default) or CredentialsPlainText.
	Credentials string `json:"credentials"`
	// TakenVariableNames are already used where the import goes, so new secret variables don't take them.
	TakenVariableNames []string `json:"takenVariableNames"`
}

type ImportErrorKind string

const (
	ImportUnreadable  ImportErrorKind = "unreadable"
	ImportMalformed   ImportErrorKind = "malformed"
	ImportUnsupported ImportErrorKind = "unsupported"
	ImportTooLarge    ImportErrorKind = "tooLarge"
	ImportCancelled   ImportErrorKind = "cancelled"
)

type ImportError struct {
	Kind   ImportErrorKind
	Reason string
}

func (e *ImportError) Error() string {
	switch e.Kind {
	case ImportMalformed:
		return "The file is not valid: " + e.Reason
	case ImportCancelled:
		return "Import was cancelled. Nothing was changed."
	}
	return e.Reason
}

func malformed(reason string) error   { return &ImportError{ImportMalformed, reason} }
func unsupported(reason string) error { return &ImportError{ImportUnsupported, reason} }
func unreadable(reason string) error  { return &ImportError{ImportUnreadable, reason} }

// ImportedCollection is the result of an import, in Tavo's model, before it is written.
type ImportedCollection struct {
	Manifest     model.CollectionManifest    `json:"manifest"`
	Nodes        []storage.Item              `json:"nodes"`
	Environments []model.EnvironmentDocument `json:"environments"`
}

// Requests are every imported request, in tree order.
func (c ImportedCollection) Requests() []model.RequestDocument {
	var out []model.RequestDocument
	var walk func([]storage.Item)
	walk = func(nodes []storage.Item) {
		for _, n := range nodes {
			if n.Request != nil {
				out = append(out, *n.Request)
			}
			walk(n.Children)
		}
	}
	walk(c.Nodes)
	return out
}

func (c ImportedCollection) folderCount() int {
	var walk func([]storage.Item) int
	walk = func(nodes []storage.Item) int {
		count := 0
		for _, n := range nodes {
			if n.Folder != nil {
				count += 1 + walk(n.Children)
			}
		}
		return count
	}
	return walk(c.Nodes)
}

type ImportSummary struct {
	Folders      int `json:"folders"`
	Requests     int `json:"requests"`
	Environments int `json:"environments"`
	Variables    int `json:"variables"`
	// Secrets are secret variables created or kept (values, if any, go to the credential store).
	Secrets int `json:"secrets"`
}

// ImportPlan is a previewed import: exactly what would be written, and every finding about it. Building
// one reads the source and writes nothing.
type ImportPlan struct {
	Format ImportFormat `json:"format"`
	// FormatTitle is the detected format and version, for example "Postman Collection v2.1.0".
	FormatTitle string             `json:"formatTitle"`
	Content     ImportedCollection `json:"content"`
	// Findings, most severe first.
	Findings []Finding `json:"findings"`
	// HasCredentials says some value was recognized as a credential (the credentials choice then matters).
	HasCredentials bool `json:"hasCredentials"`
	// SecretValues are the values of new secret variables by binding id, to store after the import is
	// written. Never written to files, logs, reports or sent to the frontend.
	SecretValues map[model.ID]string `json:"-"`
}

// Blockers are the findings that stop any import.
func (p *ImportPlan) Blockers() []Finding {
	return slices.DeleteFunc(slices.Clone(p.Findings), func(f Finding) bool { return f.Severity != Fatal })
}

func (p *ImportPlan) Summary() ImportSummary {
	s := ImportSummary{Folders: p.Content.folderCount(), Requests: len(p.Content.Requests()), Environments: len(p.Content.Environments)}
	bindings := slices.Clone(p.Content.Manifest.Variables)
	for _, e := range p.Content.Environments {
		bindings = append(bindings, e.Variables...)
	}
	s.Variables = len(bindings)
	for _, b := range bindings {
		if b.Secret {
			s.Secrets++
		}
	}
	return s
}

// What format readers produce; finishImport turns it into Tavo documents.

// importedAuth is authentication as source formats describe it. Tavo's model has no credential modes yet,
// so the ones with a fixed wire form become headers or query parameters and the rest are reported.
type importedAuth struct {
	kind authKind
	// first and second are: token and prefix; user name and password; or key name and value.
	first, second string
	inQuery       bool
}

type authKind uint8

const (
	authInherit authKind = iota
	authNone
	authBearer
	authBasic
	authAPIKey
	authUnsupported
)

type draft struct {
	name, description string
	variables         []model.VariableBinding
	auth              importedAuth
	// headers apply collection-wide (Bruno, Insomnia v5); Tavo has no place for them.
	headers      []model.KeyValue
	items        []draftNode
	environments []model.EnvironmentDocument
	// declaredSecrets are bindings the source marks secret while including a value.
	declaredSecrets map[model.ID]bool
	// collectionID is kept when the source's own ids are (Tavo only).
	collectionID *model.ID
	formatTitle  string
}

func newDraft(name, formatTitle string) *draft {
	return &draft{name: name, formatTitle: formatTitle, auth: importedAuth{kind: authNone}, declaredSecrets: map[model.ID]bool{}}
}

// draftNode is a folder or a request; exactly one is set.
type draftNode struct {
	folder  *draftFolder
	request *draftRequest
}

type draftFolder struct {
	id                model.ID
	name, description string
	auth              importedAuth
	headers           []model.KeyValue
	items             []draftNode
}

type draftRequest struct {
	id                model.ID
	name, description string
	auth              importedAuth
	http              model.HTTPRequest
}

func newDraftFolder(name string) *draftFolder { return &draftFolder{id: model.NewID(), name: name} }

func newDraftRequest(name string) *draftRequest {
	return &draftRequest{id: model.NewID(), name: name, http: model.NewHTTPRequest()}
}

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

func textBody(text, contentType string) model.Body {
	return model.Body{Type: model.BodyText, Text: text, ContentType: contentType}
}

// binding is a literal variable.
func binding(name, value string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true}
}

func newEnvironment(name string) model.EnvironmentDocument {
	return model.EnvironmentDocument{ID: model.NewID(), Name: name, Variables: []model.VariableBinding{}}
}

// PlanImport reads, detects and previews an import. It never runs scripts or shell code, never follows
// links inside a chosen folder, never fetches anything and never writes to the source.
func PlanImport(ctx context.Context, source ImportSource, options ImportOptions) (*ImportPlan, error) {
	if ctx.Err() != nil {
		return nil, &ImportError{Kind: ImportCancelled}
	}
	if options.Credentials == "" {
		options.Credentials = CredentialsAsSecrets
	}
	d, format, r, err := readSource(ctx, source)
	if err != nil {
		return nil, err
	}
	plan := finishImport(d, format, options, r)
	if ctx.Err() != nil {
		return nil, &ImportError{Kind: ImportCancelled}
	}
	return plan, nil
}

// Limits on what is read from a chosen file or folder.
const (
	maximumFileSize = 64 << 20
	maximumEntries  = 20_000
	maximumDepth    = 32
)

func tooLarge(name string) error {
	return &ImportError{ImportTooLarge, fmt.Sprintf("“%s” is larger than %d MB, the most Tavo imports from one file.", name, maximumFileSize>>20)}
}

func readSource(ctx context.Context, source ImportSource) (*draft, ImportFormat, *report, error) {
	if source.Path == "" {
		if len(source.Text) > maximumFileSize {
			return nil, "", nil, tooLarge(source.Name)
		}
		return detect(source.Text, source.Name)
	}
	// The item the user chose is resolved once; nothing inside a chosen folder is followed.
	resolved, err := filepath.Abs(source.Path)
	if err == nil {
		resolved, err = filepath.EvalSymlinks(resolved)
	}
	var info fs.FileInfo
	if err == nil {
		info, err = os.Lstat(resolved)
	}
	if err != nil {
		return nil, "", nil, unreadable("“" + filepath.Base(source.Path) + "” can't be read: " + reason(err) + ".")
	}
	if info.IsDir() {
		return readDirectory(ctx, resolved)
	}
	text, err := readImportFile(resolved)
	if err != nil {
		return nil, "", nil, err
	}
	base := filepath.Base(resolved)
	return detect(text, strings.TrimSuffix(base, filepath.Ext(base)))
}

// reason drops the operation and path that file errors repeat.
func reason(err error) string {
	if e, ok := errors.AsType[*fs.PathError](err); ok {
		return e.Err.Error()
	}
	return err.Error()
}

// readImportFile returns the UTF-8 text of a regular file, read without following a link.
func readImportFile(file string) (string, error) {
	name := filepath.Base(file)
	before, err := os.Lstat(file)
	if err != nil {
		return "", unreadable("“" + name + "” can't be read: " + reason(err) + ".")
	}
	if before.Mode()&fs.ModeSymlink != 0 {
		return "", unreadable("“" + name + "” is a symbolic link, which Tavo doesn't follow during import.")
	}
	// Checked before opening: opening a pipe or device could block.
	if !before.Mode().IsRegular() {
		return "", unreadable("“" + name + "” is not a regular file.")
	}
	f, err := os.Open(file)
	if err != nil {
		return "", unreadable("“" + name + "” can't be read: " + reason(err) + ".")
	}
	defer f.Close()
	info, err := f.Stat()
	// SameFile catches a link put in the file's place after the check.
	if err != nil || !info.Mode().IsRegular() || !os.SameFile(before, info) {
		return "", unreadable("“" + name + "” changed while it was being read.")
	}
	if info.Size() > maximumFileSize {
		return "", tooLarge(name)
	}
	data, err := io.ReadAll(io.LimitReader(f, maximumFileSize+1))
	if err != nil {
		return "", unreadable("“" + name + "” can't be read: " + reason(err))
	}
	if len(data) > maximumFileSize {
		return "", tooLarge(name)
	}
	return decodeText(data, "“"+name+"”")
}

func decodeText(data []byte, label string) (string, error) {
	if !isUTF8(data) {
		return "", malformed(label + " is not UTF-8 text.")
	}
	return strings.TrimPrefix(string(data), byteOrderMark), nil
}

// listDirectory returns the regular files and folders inside root as sorted relative paths. Hidden entries
// are skipped; links and other special files are reported and skipped.
func listDirectory(ctx context.Context, root string, r *report, entity Entity) (files, folders []string, err error) {
	var walk func(relative string, depth int) error
	walk = func(relative string, depth int) error {
		if ctx.Err() != nil {
			return &ImportError{Kind: ImportCancelled}
		}
		if depth > maximumDepth {
			return unsupported(fmt.Sprintf("The folder is nested more than %d levels deep.", maximumDepth))
		}
		entries, err := os.ReadDir(filepath.Join(root, filepath.FromSlash(relative)))
		if err != nil {
			label := relative
			if label == "" {
				label = filepath.Base(root)
			}
			return unreadable("“" + label + "” can't be read: " + reason(err))
		}
		for _, entry := range entries {
			name := entry.Name()
			if strings.HasPrefix(name, ".") || name == "node_modules" {
				continue
			}
			child := path.Join(relative, name)
			if len(files)+len(folders) >= maximumEntries {
				return &ImportError{ImportTooLarge, fmt.Sprintf("The folder has more than %d items.", maximumEntries)}
			}
			switch {
			case entry.IsDir():
				folders = append(folders, child)
				if err := walk(child, depth+1); err != nil {
					return err
				}
			case entry.Type().IsRegular():
				files = append(files, child)
			case entry.Type()&fs.ModeSymlink != 0:
				r.add("link-skipped", Lossy, entity, child, "This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
			default:
				r.add("file-skipped", Lossy, entity, child, "This is not a regular file, so it was skipped.")
			}
		}
		return nil
	}
	err = walk("", 0)
	return files, folders, err
}

func exists(file string) bool {
	_, err := os.Stat(file)
	return err == nil
}

func readDirectory(ctx context.Context, root string) (*draft, ImportFormat, *report, error) {
	has := func(name string) bool { return exists(filepath.Join(root, name)) }
	if has(storage.ManifestName) {
		r := newReport("Tavo")
		d, err := nativeCollection(root, r)
		return d, ImportTavo, r, err
	}
	if has("opencollection.yml") || has("opencollection.yaml") || has("bruno.json") {
		r := newReport("Bruno")
		d, err := brunoCollectionDraft(ctx, root, r)
		return d, ImportBruno, r, err
	}
	// A Postman export folder: one collection file and its environment files side by side.
	entries, _ := os.ReadDir(root)
	var collections, environments []os.DirEntry
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".postman_collection.json") {
			collections = append(collections, e)
		} else if strings.HasSuffix(e.Name(), ".postman_environment.json") {
			environments = append(environments, e)
		}
	}
	if len(collections) != 1 {
		return nil, "", nil, unsupported("“" + filepath.Base(root) + "” is not a collection folder Tavo can import. Choose the folder that contains collection.json, bruno.json, opencollection.yml or one Postman collection file, or choose an exported file.")
	}
	name := collections[0].Name()
	text, err := readImportFile(filepath.Join(root, name))
	if err != nil {
		return nil, "", nil, err
	}
	d, format, r, err := detect(text, strings.TrimSuffix(name, ".postman_collection.json"))
	if err != nil {
		return nil, "", nil, err
	}
	if format != ImportPostman {
		return nil, "", nil, unsupported("“" + name + "” is not a Postman collection.")
	}
	for _, e := range environments {
		name := e.Name()
		if e.Type()&fs.ModeSymlink != 0 {
			r.add("link-skipped", Lossy, Entity{KindCollection, model.NewID(), d.name}, name,
				"This is a symbolic link; Tavo doesn't follow links during import, so it was skipped.")
			continue
		}
		text, err := readImportFile(filepath.Join(root, name))
		if err != nil {
			return nil, "", nil, err
		}
		environment, format, environmentReport, err := detect(text, strings.TrimSuffix(name, ".postman_environment.json"))
		if err != nil {
			return nil, "", nil, err
		}
		if format != ImportPostmanEnvironment {
			return nil, "", nil, unsupported("“" + name + "” is not a Postman environment.")
		}
		d.environments = append(d.environments, environment.environments...)
		for id := range environment.declaredSecrets {
			d.declaredSecrets[id] = true
		}
		for _, f := range environmentReport.findings {
			r.add(f.Code, f.Severity, f.Entity, f.Field, f.Message, f.Remedy)
		}
	}
	return d, ImportPostman, r, nil
}

const unrecognized = "Tavo couldn't recognize this content. Supported: Tavo, Postman, Bruno, Insomnia, OpenAPI, Swagger, HAR, cURL, and variables as JSON or .env."

// detect recognizes text by its content.
func detect(text, name string) (*draft, ImportFormat, *report, error) {
	trimmed := strings.TrimSpace(text)
	if LooksLikeCurl(trimmed) {
		r := newReport("cURL")
		request, err := parseCurl(trimmed, r)
		if err != nil {
			return nil, "", nil, err
		}
		d := newDraft(name, "cURL command")
		d.items = []draftNode{{request: request}}
		return d, ImportCurl, r, nil
	}
	variablesDraft := func(imported []variables.Imported) (*draft, ImportFormat, *report, error) {
		d := newDraft(name, "Variables")
		label := strings.Trim(name, ". ")
		if label == "" {
			label = "Imported"
		}
		environment := newEnvironment(label)
		for _, v := range imported {
			environment.Variables = append(environment.Variables, binding(v.Name, v.Value))
		}
		d.environments = []model.EnvironmentDocument{environment}
		return d, ImportVariables, newReport("Variables"), nil
	}

	value, err := parseDocument(text)
	if err != nil {
		// .env text is not YAML-shaped (NAME=value); try it before reporting the parse error.
		if imported, envErr := variables.ParseImport(text); envErr == nil && len(imported) > 0 && !strings.HasPrefix(trimmed, "{") {
			return variablesDraft(imported)
		}
		return nil, "", nil, err
	}
	if value.kind == stringNode {
		if imported, envErr := variables.ParseImport(text); envErr == nil && len(imported) > 0 {
			return variablesDraft(imported)
		}
	}
	if !value.isObject() {
		return nil, "", nil, unsupported(unrecognized)
	}

	read := func(format ImportFormat, formatName string, reader func(r *report) (*draft, error)) (*draft, ImportFormat, *report, error) {
		r := newReport(formatName)
		d, err := reader(r)
		return d, format, r, err
	}
	if schema, ok := value.get("info").get("schema").str(); ok && strings.Contains(schema, "/json/collection/v") {
		return read(ImportPostman, "Postman", func(r *report) (*draft, error) { return postmanCollectionDraft(value, schema, r) })
	}
	if value.get("requests").isArray() && value.has("order") && !value.has("info") {
		return nil, "", nil, unsupported("Postman Collection v1 is not supported. In Postman, export the collection as v2.1.")
	}
	if scope := value.get("_postman_variable_scope").asString(); scope == "environment" || scope == "globals" {
		return read(ImportPostmanEnvironment, "Postman", func(r *report) (*draft, error) { return postmanEnvironmentDraft(value, name, r), nil })
	}
	if value.has("__export_format") {
		return read(ImportInsomnia, "Insomnia", func(r *report) (*draft, error) { return insomniaV4Draft(value, name, r) })
	}
	if kind, ok := value.get("type").str(); ok && (strings.HasSuffix(kind, ".insomnia.rest/5.0") || strings.HasPrefix(kind, "collection.insomnia.rest/")) {
		return read(ImportInsomnia, "Insomnia", func(r *report) (*draft, error) { return insomniaV5Draft(value, name, r) })
	}
	if value.has("openapi") || value.has("swagger") {
		return read(ImportOpenAPI, "OpenAPI", func(r *report) (*draft, error) { return openAPIDraft(value, name, r) })
	}
	if log := value.get("log"); log.get("entries").isArray() {
		return read(ImportHAR, "HAR", func(r *report) (*draft, error) { return harDraft(log, name, r) })
	}
	if value.has("schemaVersion") && value.has("variables") && value.has("id") {
		return read(ImportTavoEnvironment, "Tavo", func(r *report) (*draft, error) { return nativeEnvironment([]byte(text), r) })
	}
	if value.has("opencollection") {
		return nil, "", nil, unsupported("Single-file OpenCollection documents are not supported yet. Import the Bruno collection folder instead.")
	}
	if !slices.ContainsFunc(value.members, func(m member) bool {
		_, isScalar := m.value.scalar()
		return !isScalar && m.value.kind != nullNode
	}) {
		imported, err := variables.ParseImport(text)
		if err != nil {
			return nil, "", nil, malformed(err.Error())
		}
		return variablesDraft(imported)
	}
	return nil, "", nil, unsupported(unrecognized)
}
