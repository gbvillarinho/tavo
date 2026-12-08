package interchange_test

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"

	. "github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

var foreignAndNative = []ExportFormat{ExportTavo, ExportPostman, ExportInsomnia, ExportBruno}

func collectionScope() Scope         { return Scope{Kind: ScopeCollection} }
func folderScope(id model.ID) Scope  { return Scope{Kind: ScopeFolder, ID: id} }
func requestScope(id model.ID) Scope { return Scope{Kind: ScopeRequest, ID: id} }
func environmentsScope(ids ...model.ID) Scope {
	return Scope{Kind: ScopeEnvironments, Environments: ids}
}

func capture(t *testing.T, root string, scope Scope, environments *Inclusion) *Source {
	t.Helper()
	source, err := Capture(root, scope, environments, "")
	if err != nil {
		t.Fatal(err)
	}
	return source
}

func planExport(t *testing.T, root string, scope Scope, format ExportFormat, options ExportOptions) *ExportPlan {
	t.Helper()
	plan, err := PlanExport(capture(t, root, scope, nil), format, options)
	if err != nil {
		t.Fatal(err)
	}
	return plan
}

func publish(plan *ExportPlan, destination string, allowLossy bool, replacing ...storage.Fingerprint) (string, error) {
	options := PublishOptions{AllowLossy: allowLossy}
	if len(replacing) > 0 {
		options.Replacing = replacing[0]
	}
	return Publish(context.Background(), plan, destination, options)
}

func mustPublish(t *testing.T, plan *ExportPlan, destination string, allowLossy bool) string {
	t.Helper()
	output, err := publish(plan, destination, allowLossy)
	if err != nil {
		t.Fatal(err)
	}
	return output
}

func expectExportError(t *testing.T, err error) {
	t.Helper()
	if _, ok := errors.AsType[*ExportError](err); !ok {
		t.Fatalf("want an export error, got %v", err)
	}
}

func read(t *testing.T, root string) storage.Snapshot {
	t.Helper()
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		t.Fatal(err)
	}
	return snapshot
}

// outline is folders and requests in display order with their parents, for comparing two collections.
func outline(s storage.Snapshot, parent *model.ID) []string {
	in := "root"
	if parent != nil {
		in = parent.String()
	}
	var out []string
	for _, n := range s.Children(parent) {
		id := n.ID()
		if n.Folder != nil {
			out = append(out, "folder "+id.String()+" in "+in)
			out = append(out, outline(s, &id)...)
		} else {
			out = append(out, "request "+id.String()+" in "+in)
		}
	}
	return out
}

func documents(s storage.Snapshot) []model.EnvironmentDocument {
	var out []model.EnvironmentDocument
	for _, e := range s.Environments {
		out = append(out, e.Document)
	}
	return out
}

func requestIDs(s storage.Snapshot) []model.ID {
	var out []model.ID
	for _, r := range s.Requests {
		out = append(out, r.ID())
	}
	return out
}

func has(findings []Finding, match func(Finding) bool) bool {
	return slices.ContainsFunc(findings, match)
}

func hasCode(findings []Finding, code string) bool {
	return has(findings, func(f Finding) bool { return f.Code == code })
}

// NativeExportTests.swift

func TestWholeCollectionReopensWithTheSameDefinitions(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	before := testsupport.Tree(t, fixture.Root)
	plan := planExport(t, fixture.Root, collectionScope(), ExportTavo, ExportOptions{})
	if blockers := plan.Blockers(false); len(blockers) > 0 {
		t.Fatalf("blockers: %v", blockers)
	}
	output := mustPublish(t, plan, filepath.Join(directory, "Out"), false)

	original, copied := read(t, fixture.Root), read(t, output)
	if len(copied.Issues) > 0 {
		t.Errorf("issues: %v", copied.Issues)
	}
	if !reflect.DeepEqual(copied.Manifest, original.Manifest) {
		t.Errorf("manifest changed: %+v", copied.Manifest)
	}
	if !slices.Equal(outline(copied, nil), outline(original, nil)) {
		t.Errorf("outline:\n%v\n%v", outline(copied, nil), outline(original, nil))
	}
	for _, folder := range original.Folders {
		if got, _ := copied.Folder(folder.ID()); got.Manifest != folder.Manifest {
			t.Errorf("folder %s: %+v", folder.Manifest.Name, got.Manifest)
		}
	}
	for _, request := range original.Requests {
		if got, _ := copied.Request(request.ID()); !reflect.DeepEqual(got.Document, request.Document) {
			t.Errorf("request %s: %+v", request.Document.Name, got.Document)
		}
	}
	if !reflect.DeepEqual(documents(copied), documents(original)) {
		t.Errorf("environments changed")
	}
	// The source is read, never written.
	if !reflect.DeepEqual(testsupport.Tree(t, fixture.Root), before) {
		t.Errorf("the source changed")
	}
}

func TestOutputIsDeterministic(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	for _, format := range foreignAndNative {
		first := planExport(t, fixture.Root, collectionScope(), format, ExportOptions{})
		second := planExport(t, fixture.Root, collectionScope(), format, ExportOptions{})
		if !reflect.DeepEqual(first.Artifact, second.Artifact) || !slices.Equal(first.Findings, second.Findings) {
			t.Errorf("%s differs between two runs", format)
		}
	}
}

func TestFolderSubsetKeepsItsAncestorsAndTheCollectionSettings(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	source := capture(t, fixture.Root, folderScope(fixture.Deep), nil)
	if !reflect.DeepEqual(source.ContextFolders, map[model.ID]bool{fixture.Users: true}) {
		t.Errorf("context folders: %v", source.ContextFolders)
	}
	if len(source.Environments) != 0 {
		t.Errorf("subsets include no environments by default")
	}
	plan, err := PlanExport(source, ExportTavo, ExportOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if want := (ExportSummary{Folders: 1, Requests: 1, ContextFolders: 1, Files: 4}); plan.Summary != want {
		t.Errorf("summary: %+v", plan.Summary)
	}
	copied := read(t, mustPublish(t, plan, filepath.Join(directory, "Out"), false))
	if copied.Manifest.ID != fixture.CollectionID || len(copied.Manifest.Variables) != 6 {
		t.Errorf("collection variables come along: %+v", copied.Manifest)
	}
	if _, ok := copied.Folder(fixture.Deep); !ok || len(copied.Folders) != 2 {
		t.Errorf("folders: %+v", copied.Folders)
	}
	if !slices.Equal(requestIDs(copied), []model.ID{fixture.Create}) {
		t.Errorf("requests: %v", requestIDs(copied))
	}
	if r, _ := copied.Request(fixture.Create); r.Parent == nil || *r.Parent != fixture.Deep {
		t.Errorf("parent: %v", r.Parent)
	}
	if users, _ := copied.Folder(fixture.Users); users.Manifest.Auth.Type != model.AuthNone {
		t.Errorf("inherited settings are kept: %+v", users.Manifest)
	}
}

func TestRequestSubsetWithChosenEnvironment(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	source := capture(t, fixture.Root, requestScope(fixture.Purge), &Inclusion{Mode: IncludeOnly, IDs: []model.ID{fixture.Prod}})
	plan, err := PlanExport(source, ExportTavo, ExportOptions{})
	if err != nil {
		t.Fatal(err)
	}
	copied := read(t, mustPublish(t, plan, filepath.Join(directory, "Out"), false))
	if !slices.Equal(requestIDs(copied), []model.ID{fixture.Purge}) {
		t.Errorf("requests: %v", requestIDs(copied))
	}
	if r, _ := copied.Request(fixture.Purge); r.Document.HTTP.Method != "purge" {
		t.Errorf("method: %q", r.Document.HTTP.Method)
	}
	if len(copied.Folders) != 1 || copied.Folders[0].ID() != fixture.Admin {
		t.Errorf("folders: %+v", copied.Folders)
	}
	if len(copied.Environments) != 1 || copied.Environments[0].ID() != fixture.Prod || !copied.Environments[0].Document.ConfirmBeforeSending {
		t.Errorf("environments: %+v", copied.Environments)
	}
}

func TestEnvironmentsExportAsCanonicalFiles(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	one := planExport(t, fixture.Root, environmentsScope(fixture.Dev), ExportTavo, ExportOptions{})
	if one.Artifact.Layout != LayoutFile || one.Artifact.SuggestedName != "dev.env.json" {
		t.Fatalf("artifact: %s %s", one.Artifact.Layout, one.Artifact.SuggestedName)
	}
	// Canonical bytes, identical to the file Tavo wrote.
	text := string(one.Artifact.Files[0].Data)
	if text != testsupport.ReadFile(t, fixture.Path("environments/dev.env.json")) {
		t.Errorf("bytes differ:\n%s", text)
	}
	// A secret binding is written as it is stored: name and id, never a value.
	if !strings.Contains(text, `"secret" : true`) {
		t.Errorf("no secret marker:\n%s", text)
	}

	both := planExport(t, fixture.Root, environmentsScope(fixture.Prod, fixture.Dev), ExportTavo, ExportOptions{})
	var paths []string
	for _, f := range both.Artifact.Files {
		paths = append(paths, f.Path)
	}
	if both.Artifact.Layout != LayoutDirectory || !slices.Equal(paths, []string{"prod.env.json", "dev.env.json"}) {
		t.Errorf("both: %s %v", both.Artifact.Layout, paths)
	}
}

func TestUnknownContentInTheSelectionBlocksEveryFormat(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	text := testsupport.ReadFile(t, fixture.Path("users/deep/create.request.json"))
	changed := strings.Replace(text, `"name" : "Create"`, `"name" : "Create", "script" : "x"`, 1)
	if changed == text {
		t.Fatal("the fixture file has no name line")
	}
	fixture.Write("users/deep/create.request.json", changed)

	for _, format := range foreignAndNative {
		plan := planExport(t, fixture.Root, folderScope(fixture.Users), format, ExportOptions{})
		if !has(plan.Blockers(true), func(f Finding) bool { return f.Code == "unsupported-content" && f.Severity == Fatal }) {
			t.Errorf("%s: %v", format, plan.Findings)
		}
	}
	// Outside the selection it doesn't matter.
	admin := planExport(t, fixture.Root, folderScope(fixture.Admin), ExportTavo, ExportOptions{})
	if blockers := admin.Blockers(false); len(blockers) > 0 {
		t.Errorf("admin: %v", blockers)
	}
}

func TestASkippedFileInTheSelectionBlocks(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	fixture.Write("users/broken.request.json", "{ not json")
	users := capture(t, fixture.Root, folderScope(fixture.Users), nil)
	if !has(users.Findings, func(f Finding) bool { return f.Code == "unreadable-file" && f.Field == "users/broken.request.json" }) {
		t.Errorf("users: %v", users.Findings)
	}
	if !hasCode(capture(t, fixture.Root, collectionScope(), nil).Findings, "unreadable-file") {
		t.Errorf("the whole collection holds the broken file")
	}
	if found := capture(t, fixture.Root, folderScope(fixture.Admin), nil).Findings; len(found) > 0 {
		t.Errorf("admin: %v", found)
	}
}

func TestAnUnrecoveredOperationBlocks(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	root, err := filepath.EvalSymlinks(fixture.Root)
	if err != nil {
		t.Fatal(err)
	}
	journal := filepath.Join(directory, "journal")
	id := model.NewID()
	testsupport.WriteFile(t, filepath.Join(journal, id.String()+".json"), fmt.Sprintf(`{"id":%q,"root":%q,"steps":[]}`, id.String(), root))
	source, err := Capture(fixture.Root, collectionScope(), nil, journal)
	if err != nil {
		t.Fatal(err)
	}
	if len(source.Findings) != 1 || source.Findings[0].Code != "interrupted-operation" {
		t.Errorf("findings: %v", source.Findings)
	}
}

func TestASelectionThatNoLongerExistsIsReported(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	_, err := Capture(fixture.Root, folderScope(model.NewID()), nil, "")
	expectExportError(t, err)
	_, err = Capture(fixture.Root, collectionScope(), &Inclusion{Mode: IncludeOnly, IDs: []model.ID{model.NewID()}}, "")
	expectExportError(t, err)
	_, err = Capture(directory, collectionScope(), nil, "")
	expectExportError(t, err)
}

func TestChangesAfterCaptureStopPublication(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := planExport(t, fixture.Root, folderScope(fixture.Users), ExportTavo, ExportOptions{})

	// An edit to a selected file.
	original := testsupport.ReadFile(t, fixture.Path("users/get-user.request.json"))
	fixture.Write("users/get-user.request.json", original+" ")
	_, err := publish(plan, filepath.Join(directory, "A"), false)
	expectExportError(t, err)
	fixture.Write("users/get-user.request.json", original)

	// A new request inside the selection.
	http := model.NewHTTPRequest()
	http.URL = "https://api.example.test/new"
	fixture.PutRequest(model.RequestDocument{ID: model.NewID(), Name: "New", HTTP: http}, "users/new.request.json")
	_, err = publish(plan, filepath.Join(directory, "B"), false)
	expectExportError(t, err)
	if err := os.Remove(fixture.Path("users/new.request.json")); err != nil {
		t.Fatal(err)
	}

	// A change outside the selection doesn't matter.
	fixture.PutRequest(model.RequestDocument{ID: model.NewID(), Name: "Elsewhere", HTTP: http}, "admin/elsewhere.request.json")
	mustPublish(t, plan, filepath.Join(directory, "C"), false)
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"C", "Shop"}) {
		t.Errorf("entries: %v", got)
	}
}

// ExportPrivacyTests.swift

// Synthetic credentials; none of them is real.
var canaries = []string{
	"canary-header-7Q9", "canary-query-4KX", "canary-userinfo-8PL", "canary-urlquery-2ZD", "canary-json-5MV",
	"canary-form-3RB", "canary-var-6TT", "canary-env-1HW", "ghp_" + strings.Repeat("C", 36),
}

// leakyCollection holds each canary somewhere a credential could hide, including disabled rows.
func leakyCollection(t *testing.T, directory string) *testsupport.ExportFixture {
	fixture := testsupport.NewExportFixture(t, directory)
	c := canaries
	none := model.Auth{Type: model.AuthNone}
	fixture.PutCollection(model.CollectionManifest{ID: fixture.CollectionID, Name: "Shop", Auth: none, Variables: []model.VariableBinding{
		testsupport.Literal("apiKey", c[6]), testsupport.Literal("base", "https://api.example.test"),
	}})
	health := model.NewHTTPRequest()
	health.Method = "POST"
	health.URL = "https://user:" + c[2] + "@api.example.test/health?access_token=" + c[3] + "&page=2"
	health.Query = []model.KeyValue{testsupport.Disabled("api_key", c[1])}
	health.Headers = []model.KeyValue{testsupport.Row("X-Session", "s="+c[0]), testsupport.Row("X-Note", c[8])}
	health.Body = model.Body{Type: model.BodyText, Text: `{"user": {"password": "` + c[4] + `"}, "ok": "{{base}}"}`, ContentType: "application/json"}
	fixture.PutRequest(model.RequestDocument{ID: fixture.Health, Name: "Health", Order: 1024, HTTP: health}, "health.request.json")
	zeta := model.NewHTTPRequest()
	zeta.Method, zeta.URL = "POST", "{{base}}/login"
	zeta.Body = model.Body{Type: model.BodyText, Text: "user=ada&password=" + c[5], ContentType: "application/x-www-form-urlencoded"}
	fixture.PutRequest(model.RequestDocument{ID: fixture.Zeta, Name: "Zeta", Order: 512, HTTP: zeta}, "zeta.request.json")
	fixture.PutEnvironment(model.EnvironmentDocument{ID: fixture.Dev, Name: "Dev", Order: 1024, Variables: []model.VariableBinding{
		testsupport.Literal("client_secret", c[7]), testsupport.Literal("token", "{{apiKey}}"),
	}}, "environments/dev.env.json")
	return fixture
}

func reportText(findings []Finding) string {
	var b strings.Builder
	for _, f := range findings {
		fmt.Fprintln(&b, f.Entity.Label(), f.Field, f.Message, f.Remedy)
	}
	return b.String()
}

func everything(plan *ExportPlan) string {
	var b strings.Builder
	for _, f := range plan.Artifact.Files {
		fmt.Fprintf(&b, "%s\n%s\n", f.Path, f.Data)
	}
	return b.String() + reportText(plan.Findings) + plan.Artifact.SuggestedName
}

func TestEverySuspectedCredentialIsFoundAndTheRedactedCopyHasNone(t *testing.T) {
	for _, format := range foreignAndNative {
		t.Run(string(format), func(t *testing.T) {
			directory := t.TempDir()
			fixture := leakyCollection(t, directory)
			unredacted := planExport(t, fixture.Root, collectionScope(), format, ExportOptions{})
			security := 0
			fields := map[string]bool{}
			for _, f := range unredacted.Findings {
				if f.Severity == Security {
					security++
					fields[f.Field] = true
				}
			}
			for _, want := range []string{
				"header 1 “X-Session”", "header 2 “X-Note”", "query parameter 1 “api_key”", "URL user information",
				"URL query “access_token”", "body field “password”", "collection variable “apiKey”", "environment variable “client_secret”",
			} {
				if !fields[want] {
					t.Errorf("no finding for %s in %v", want, fields)
				}
			}
			if got := len(unredacted.Blockers(true)); got != security {
				t.Errorf("unredacted export is refused: %d blockers, %d security findings", got, security)
			}
			refused := filepath.Join(directory, "refused")
			_, err := publish(unredacted, refused, true)
			expectExportError(t, err)
			if _, err := os.Stat(refused); err == nil {
				t.Errorf("something was written")
			}
			// Findings name where, never what.
			reports := reportText(unredacted.Findings)
			for _, canary := range canaries {
				if strings.Contains(reports, canary) {
					t.Errorf("%s in the findings", canary)
				}
			}

			redacted := planExport(t, fixture.Root, collectionScope(), format, ExportOptions{Redact: true})
			if blockers := redacted.Blockers(true); len(blockers) > 0 {
				t.Fatalf("blockers: %v", blockers)
			}
			output := mustPublish(t, redacted, filepath.Join(directory, "out"), true)
			var written strings.Builder
			if info, err := os.Stat(output); err != nil {
				t.Fatal(err)
			} else if info.IsDir() {
				for path, content := range testsupport.Tree(t, output) {
					fmt.Fprintf(&written, "%s\n%s\n", path, content)
				}
			} else {
				written.WriteString(filepath.Base(output) + "\n" + testsupport.ReadFile(t, output))
			}
			for _, canary := range canaries {
				if strings.Contains(written.String(), canary) || strings.Contains(everything(redacted), canary) {
					t.Errorf("%s in the %s export", canary, format)
				}
			}
			// A variable reference is kept: it names the credential instead of holding it.
			if !strings.Contains(written.String(), "apiKey") {
				t.Errorf("the reference is gone")
			}
		})
	}
}

func TestReferencesAndDocumentedSchemesAreNotCredentials(t *testing.T) {
	for _, value := range []string{"{{token}}", "Bearer {{token}}", "Basic {{basic}}", "token {{gh}}", "{{$uuid}}"} {
		if !IsReferenceOnly(value) {
			t.Errorf("%q names its credential", value)
		}
	}
	// The save-time check accepts short words around a reference; export does not.
	for _, value := range []string{"abc{{token}}", "Bearer x{{token}}", "{{user}}:{{password}}", "Bearerish {{token}}", "Bearer  literal"} {
		if IsReferenceOnly(value) {
			t.Errorf("%q may hold a credential", value)
		}
	}
}

func TestABodyWithoutFindingsIsWrittenByteForByte(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, requestScope(fixture.Create), ExportTavo, ExportOptions{Redact: true})
	i := slices.IndexFunc(plan.Artifact.Files, func(f File) bool { return strings.HasSuffix(f.Path, "create.request.json") })
	if i < 0 {
		t.Fatalf("no request file: %+v", plan.Artifact)
	}
	document, _, err := model.ReadRequest(plan.Artifact.Files[i].Data)
	if err != nil {
		t.Fatal(err)
	}
	want := model.Body{Type: model.BodyText, Text: `{"name": "{{name}}", "literal": "\{{kept}}"}`, ContentType: "application/json"}
	if document.HTTP.Body != want {
		t.Errorf("body: %+v", document.HTTP.Body)
	}
}

func TestANameThatLooksLikeACredentialIsReplacedInTheCopy(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	token := "xoxb-" + strings.Repeat("9", 20)
	http := model.NewHTTPRequest()
	http.URL = "{{base}}/z"
	fixture.PutRequest(model.RequestDocument{ID: fixture.Zeta, Name: "Call " + token, Order: 512, HTTP: http}, "zeta.request.json")
	plan := planExport(t, fixture.Root, requestScope(fixture.Zeta), ExportPostman, ExportOptions{Redact: true})
	if !hasCode(plan.Findings, "credential-in-name") || strings.Contains(everything(plan), token) {
		t.Errorf("the name survived: %v", plan.Findings)
	}
}

// ExportPublisherTests.swift

// filePlan is a single-file export (a Postman collection without environments).
func filePlan(t *testing.T, fixture *testsupport.ExportFixture) *ExportPlan {
	t.Helper()
	plan, err := PlanExport(capture(t, fixture.Root, collectionScope(), &Inclusion{Mode: IncludeNone}), ExportPostman, ExportOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return plan
}

func TestAnExistingFolderIsNeverReplaced(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	destination := filepath.Join(directory, "Out")
	testsupport.WriteFile(t, filepath.Join(destination, "notes.txt"), "mine")
	plan := planExport(t, fixture.Root, collectionScope(), ExportTavo, ExportOptions{})

	_, err := publish(plan, destination, false)
	expectExportError(t, err)
	_, err = publish(plan, destination, false, storage.FingerprintOf(nil))
	expectExportError(t, err)
	if got := testsupport.Entries(t, destination); !slices.Equal(got, []string{"notes.txt"}) {
		t.Errorf("destination: %v", got)
	}
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"Out", "Shop"}) {
		t.Errorf("no staging left behind: %v", got)
	}
}

func TestAnExistingFileIsReplacedOnlyAsReviewed(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := filePlan(t, fixture)
	destination := filepath.Join(directory, "shop.json")
	testsupport.WriteFile(t, destination, "old")
	if err := os.Chmod(destination, 0o640); err != nil {
		t.Fatal(err)
	}

	_, err := publish(plan, destination, true)
	expectExportError(t, err)
	if got := testsupport.ReadFile(t, destination); got != "old" {
		t.Errorf("content: %q", got)
	}

	reviewed := Inspect(destination)
	if reviewed.Kind != DestinationFile {
		t.Fatalf("not a file: %+v", reviewed)
	}
	testsupport.WriteFile(t, destination, "changed meanwhile")
	_, err = publish(plan, destination, true, reviewed.Fingerprint)
	expectExportError(t, err)
	if got := testsupport.ReadFile(t, destination); got != "changed meanwhile" {
		t.Errorf("content: %q", got)
	}

	if _, err := publish(plan, destination, true, storage.FingerprintOf([]byte("changed meanwhile"))); err != nil {
		t.Fatal(err)
	}
	if testsupport.ReadFile(t, destination) != string(plan.Artifact.Files[0].Data) {
		t.Errorf("not replaced")
	}
	info, err := os.Stat(destination)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o640 {
		t.Errorf("replacing keeps the file's permissions: %v", info.Mode())
	}
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"Shop", "shop.json"}) {
		t.Errorf("entries: %v", got)
	}
}

func TestNewOutputIsExclusive(t *testing.T) {
	directory := t.TempDir()
	plan := filePlan(t, testsupport.NewExportFixture(t, directory))
	destination := filepath.Join(directory, "shop.json")
	mustPublish(t, plan, destination, true)
	_, err := publish(plan, destination, true)
	expectExportError(t, err)
}

func TestDestinationsThatOverlapTheSourceOrAreLinksAreRefused(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := planExport(t, fixture.Root, collectionScope(), ExportTavo, ExportOptions{})
	before := testsupport.Tree(t, fixture.Root)
	for _, destination := range []string{fixture.Path("copy"), fixture.Root, directory} {
		_, err := publish(plan, destination, false)
		expectExportError(t, err)
	}

	link := filepath.Join(directory, "link")
	if err := os.Symlink(filepath.Join(directory, "elsewhere"), link); err != nil {
		t.Skip("symbolic links are not available:", err)
	}
	_, err := publish(plan, link, false)
	expectExportError(t, err)
	if _, err := os.Stat(filepath.Join(directory, "elsewhere")); err == nil {
		t.Errorf("the link was followed")
	}
	if !reflect.DeepEqual(testsupport.Tree(t, fixture.Root), before) {
		t.Errorf("the source changed")
	}
}

func TestCancellationBeforePublishingWritesNothing(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := planExport(t, fixture.Root, collectionScope(), ExportTavo, ExportOptions{})
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	_, err := Publish(ctx, plan, filepath.Join(directory, "Out"), PublishOptions{})
	expectExportError(t, err)
	if got := testsupport.Entries(t, directory); !slices.Equal(got, []string{"Shop"}) {
		t.Errorf("entries: %v", got)
	}
}

func TestAFailedWriteLeavesTheDestinationAsItWas(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("needs directory permissions that stop writing")
	}
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	plan := planExport(t, fixture.Root, collectionScope(), ExportTavo, ExportOptions{})
	locked := filepath.Join(directory, "locked")
	if err := os.Mkdir(locked, 0o555); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(locked, 0o755) })
	_, err := publish(plan, filepath.Join(locked, "Out"), false)
	expectExportError(t, err)
	if got := testsupport.Entries(t, locked); len(got) > 0 {
		t.Errorf("entries: %v", got)
	}
}

// CurlExportTests.swift: the export around the command.

func curlOutput(t *testing.T, plan *ExportPlan) string {
	t.Helper()
	command, ok := plan.Artifact.Text()
	if !ok {
		t.Fatalf("no command: %v", plan.Findings)
	}
	return command
}

func TestSavedRequestTemplateKeepsReferencesAndLiteralText(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, requestScope(fixture.Create), ExportCurl, ExportOptions{})
	command := curlOutput(t, plan)
	// The escaped \{{kept}} is sent as {{kept}}, and is not listed as something to fill in.
	for _, want := range []string{"--url '{{base}}/users'", `--data-raw '{"name": "{{name}}", "literal": "{{kept}}"}'`} {
		if !strings.Contains(command, want) {
			t.Errorf("no %s in %s", want, command)
		}
	}
	if !has(plan.Findings, func(f Finding) bool {
		return f.Code == "needs-substitution" && strings.Contains(f.Message, "{{base}}, {{name}}") && !strings.Contains(f.Message, "kept")
	}) || !hasCode(plan.Findings, "literal-braces") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestSharedValuesUseOnlySavedDefinitions(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	source := capture(t, fixture.Root, requestScope(fixture.GetUser), &Inclusion{Mode: IncludeOnly, IDs: []model.ID{fixture.Dev}})
	plan, err := PlanExport(source, ExportCurl, ExportOptions{Curl: CurlValues{Shared: true, Environment: &fixture.Dev}})
	if err != nil {
		t.Fatal(err)
	}
	command := curlOutput(t, plan)
	// The secret stays a placeholder: nothing reads the credential store.
	for _, want := range []string{"--url 'http://localhost:8080/users/42?fields=id,name&tag=a&tag='", "-H 'Authorization: Bearer {{token}}'"} {
		if !strings.Contains(command, want) {
			t.Errorf("no %s in %s", want, command)
		}
	}
	if strings.Contains(command, "{{$uuid}}") {
		t.Errorf("one dynamic snapshot is substituted: %s", command)
	}
	none := planExport(t, fixture.Root, requestScope(fixture.GetUser), ExportCurl, ExportOptions{Curl: CurlValues{Shared: true}})
	if got := curlOutput(t, none); !strings.Contains(got, "https://api.example.test/users/42") {
		t.Errorf("collection values: %s", got)
	}
}

func TestCurlIsOnlyForOneRequest(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	plan := planExport(t, fixture.Root, collectionScope(), ExportCurl, ExportOptions{})
	if !hasCode(plan.Blockers(true), "curl-scope") {
		t.Errorf("findings: %v", plan.Findings)
	}
	if slices.Contains(AvailableFormats(collectionScope()), ExportCurl) {
		t.Errorf("cURL is offered for a collection")
	}
}
