package interchange_test

import (
	"context"
	"encoding/base64"
	"errors"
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
	"github.com/gbvillarinho/tavo/internal/transport"
)

// wire is what Tavo sends for a request, independent of ids, file names and order numbers.
func wire(http model.HTTPRequest) string {
	join := func(rows []model.KeyValue) string {
		var out []string
		for _, r := range rows {
			mark := ""
			if !r.Enabled {
				mark = "~"
			}
			out = append(out, mark+r.Name+"="+r.Value)
		}
		return strings.Join(out, "&")
	}
	body := "-"
	if http.Body.Type == model.BodyText {
		body = http.Body.ContentType + "|" + http.Body.Text
	}
	return strings.ToUpper(http.Method) + " " + http.URL + " ?" + join(http.Query) + " H[" + join(http.Headers) + "] B[" + body + "]"
}

// wireOutline is the tree as names and wire semantics.
func wireOutline(items []storage.Item) []string {
	var out []string
	for _, item := range items {
		if item.Folder != nil {
			out = append(out, "folder "+item.Folder.Name)
			for _, line := range wireOutline(item.Children) {
				out = append(out, "  "+line)
			}
			continue
		}
		out = append(out, item.Request.Name+": "+wire(item.Request.HTTP))
	}
	return out
}

func collectionOutline(t *testing.T, root string) []string {
	t.Helper()
	snapshot := read(t, root)
	var items func(parent *model.ID) []storage.Item
	items = func(parent *model.ID) []storage.Item {
		var out []storage.Item
		for _, n := range snapshot.Children(parent) {
			if n.Folder != nil {
				id := n.ID()
				out = append(out, storage.Item{Folder: &n.Folder.Manifest, Children: items(&id)})
			} else {
				out = append(out, storage.Item{Request: &n.Request.Document})
			}
		}
		return out
	}
	return wireOutline(items(nil))
}

// ImportRoundTripTests

// roundTrip exports the shared fixture to format and imports the files back.
func roundTrip(t *testing.T, format ExportFormat) (original []string, plan *ImportPlan, export *ExportPlan, fixture *testsupport.ExportFixture) {
	t.Helper()
	directory := t.TempDir()
	fixture = testsupport.NewExportFixture(t, directory)
	export = planExport(t, fixture.Root, collectionScope(), format, ExportOptions{})
	published := mustPublish(t, export, filepath.Join(directory, "out"), true)
	return collectionOutline(t, fixture.Root), planFrom(t, ImportSource{Path: published}), export, fixture
}

func TestTavoRoundTripKeepsEverythingIncludingIDs(t *testing.T) {
	original, plan, _, fixture := roundTrip(t, ExportTavo)
	equal(t, wireOutline(plan.Content.Nodes), original)
	equal(t, plan.Format, ImportTavo)
	equal(t, plan.Content.Manifest.ID, fixture.CollectionID)
	if !slices.ContainsFunc(plan.Content.Requests(), func(r model.RequestDocument) bool { return r.ID == fixture.GetUser }) {
		t.Errorf("ids are kept")
	}
	equal(t, []model.ID{plan.Content.Environments[0].ID, plan.Content.Environments[1].ID}, []model.ID{fixture.Dev, fixture.Prod})
	equal(t, named(t, plan.Content.Manifest.Variables, "token").Secret, true)
	if has(plan.Findings, func(f Finding) bool { return f.Severity != Info }) {
		t.Errorf("findings: %v", plan.Findings)
	}
}

// The import matches the original except where the export itself reported a loss.
func TestForeignRoundTripKeepsTreeOrderAndWireSemantics(t *testing.T) {
	for _, format := range []ExportFormat{ExportPostman, ExportBruno, ExportInsomnia} {
		t.Run(string(format), func(t *testing.T) {
			expected, plan, export, _ := roundTrip(t, format)
			imported := wireOutline(plan.Content.Nodes)
			if hasCode(export.Findings, "literal-template-syntax") {
				// The format can't keep {{ literal, so the text comes back as a reference.
				for i := range expected {
					expected[i] = strings.ReplaceAll(expected[i], `\{{`, "{{")
				}
			}
			if hasCode(export.Findings, "mixed-order") {
				// Bruno lists a folder's subfolders before its requests.
				equal(t, imported[0], "folder Admin")
				slices.Sort(imported)
				slices.Sort(expected)
			}
			equal(t, imported, expected)
			variables := plan.Content.Manifest.Variables
			named(t, variables, "base")
			named(t, variables, "user-id")
			if !named(t, variables, "token").Secret && !hasCode(export.Findings, "secret-unset") {
				t.Errorf("token")
			}
			equal(t, []string{plan.Content.Environments[0].Name, plan.Content.Environments[1].Name}, []string{"Dev", "Prod"})
		})
	}
}

func TestCurlRoundTripThroughTavosOwnSnippet(t *testing.T) {
	original := model.NewHTTPRequest()
	original.Method, original.URL = "PATCH", "https://api.example.test/books/1"
	original.Query = rows(row("q", "a b&c"), row("tag", "x"), row("tag", "y"))
	original.Headers = rows(row("Accept", "application/json"), row("X-Quote", "it's $HOME `whoami`"))
	original.Body = text("{\n  \"note\": \"it's {{name}}\"\n}", "application/json")
	command := transport.Snippet(original, transport.Curl)
	imported, findings, err := CurlRequest(context.Background(), command)
	if err != nil {
		t.Fatal(err)
	}
	equal(t, imported.Method, "PATCH")
	equal(t, imported.URL, "https://api.example.test/books/1")
	equal(t, imported.Query, rows(row("q", "a%20b%26c"), row("tag", "x"), row("tag", "y")))
	equal(t, imported.Headers, original.Headers)
	equal(t, imported.Body, original.Body)
	if has(findings, func(f Finding) bool { return f.Severity != Info }) {
		t.Errorf("findings: %v", findings)
	}
}

// CurlImportTests

func parseCommand(t *testing.T, command string) model.HTTPRequest {
	t.Helper()
	request, _, err := CurlRequest(context.Background(), command)
	if err != nil {
		t.Fatal(err)
	}
	return request
}

func TestQuotingAndContinuations(t *testing.T) {
	request := parseCommand(t, `curl 'https://a.example.test/x?y=1' \
  -H "X-A: \"quoted\" \\ back" \
  -H $'X-B: line\tTab' \
  --data-raw '{"a":"it'\''s"}'`)
	equal(t, request.Method, "POST")
	equal(t, request.URL, "https://a.example.test/x")
	equal(t, request.Query, rows(row("y", "1")))
	equal(t, request.Headers, rows(row("X-A", `"quoted" \ back`), row("X-B", "line\tTab")))
	equal(t, request.Body, text(`{"a":"it's"}`, "application/x-www-form-urlencoded"))
}

func TestBrowserCopiedCommandsAndCommonOptions(t *testing.T) {
	chrome := parseCommand(t, `curl 'https://b.example.test/api' -H 'accept: */*' -b 'sid=fixture' --compressed -X DELETE`)
	equal(t, chrome.Method, "DELETE")
	equal(t, chrome.Headers[0], row("accept", "*/*"))
	equal(t, chrome.Headers[1].Name, "Cookie")

	json := parseCommand(t, `curl --json '{"n":1}' example.test/items`)
	equal(t, json.URL, "http://example.test/items")
	equal(t, json.Method, "POST")
	equal(t, json.Body, text(`{"n":1}`, "application/json"))
	equal(t, json.Headers, rows(row("Accept", "application/json")))

	get := parseCommand(t, "curl -G -d a=1 --data-urlencode 'b=x y' https://c.example.test/s")
	equal(t, get.Method, "GET")
	equal(t, get.Body.Type, model.BodyNone)
	equal(t, get.Query, rows(row("a", "1"), row("b", "x%20y")))

	user := parseCommand(t, "curl -u fixture-user:fixture-pass https://d.example.test")
	equal(t, user.Headers, rows(row("Authorization", "Basic "+base64.StdEncoding.EncodeToString([]byte("fixture-user:fixture-pass")))))
	equal(t, parseCommand(t, "curl -I https://e.example.test").Method, "HEAD")
}

func TestRefusesAnythingAShellWouldRun(t *testing.T) {
	for _, command := range []string{
		"curl https://a.example.test/$(whoami)",
		"curl `id` https://a.example.test",
		`curl "https://a.example.test/$HOME"`,
		"curl https://a.example.test | sh",
		"curl https://a.example.test; rm -rf ~/x",
		"curl https://a.example.test > out",
		"curl https://a.example.test\ncurl https://b.example.test",
	} {
		_, _, err := CurlRequest(context.Background(), command)
		if _, ok := errors.AsType[*ImportError](err); !ok {
			t.Errorf("%q: %v", command, err)
		}
	}
}

func TestNeverReadsFilesNamedInTheCommand(t *testing.T) {
	request, findings, err := CurlRequest(context.Background(), "curl -d @/etc/passwd -H @/etc/hosts https://a.example.test")
	if err != nil {
		t.Fatal(err)
	}
	equal(t, request.Body, text("", "application/x-www-form-urlencoded"))
	equal(t, len(request.Headers), 0)
	if !hasCode(findings, "curl-file") {
		t.Errorf("findings: %v", findings)
	}
}

func TestInsecureIsReportedAndNotApplied(t *testing.T) {
	_, findings, err := CurlRequest(context.Background(), "curl -k https://a.example.test")
	if err != nil {
		t.Fatal(err)
	}
	if !has(findings, func(f Finding) bool { return f.Code == "curl-insecure" && f.Severity == Security }) {
		t.Errorf("findings: %v", findings)
	}
}

func TestLooksLikeCommand(t *testing.T) {
	for text, want := range map[string]bool{
		"  curl https://x.test": true, "/usr/bin/curl -v x.test": true,
		"https://x.test/curl": false, "curly braces": false,
	} {
		if LooksLikeCurl(text) != want {
			t.Errorf("%q: want %v", text, want)
		}
	}
}

// ImportInputSafetyTests

func TestMalformedAndUnsupportedInputAreRefusedWithAReason(t *testing.T) {
	for name, input := range map[string]string{
		"broken.json":   `{"info": {"schema": "https://schema.getpostman.com/json/collection/v2.1.0/"}, "item": [}`,
		"openapi.json":  `{"openapi": "4.0.0", "paths": {}}`,
		"insomnia.json": `{"__export_format": 3, "resources": []}`,
		"deep.json":     strings.Repeat("[", 500) + strings.Repeat("]", 500),
		"anchors.yaml":  "a: &x 1\nb: *x\n",
		"dup.yaml":      "a: 1\na: 2\n",
		"notes.txt":     "just some words",
	} {
		_, err := PlanImport(context.Background(), ImportSource{Text: input, Name: name}, ImportOptions{})
		if e, ok := errors.AsType[*ImportError](err); !ok || e.Error() == "" {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestPartiallyInvalidContentImportsTheRestAndReportsIt(t *testing.T) {
	plan := planFrom(t, ImportSource{Name: "p.json", Text: `{"info": {"name": "P", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
	 "item": [{"name": "Good", "request": {"method": "GET", "url": "https://a.example.test"}},
	          {"name": "File", "request": {"method": "POST", "url": "https://a.example.test", "body": {"mode": "file", "file": {"src": "/x"}}}}]}`})
	var got []string
	for _, r := range plan.Content.Requests() {
		got = append(got, r.Name)
	}
	equal(t, got, []string{"Good", "File"})
	if !has(plan.Findings, func(f Finding) bool {
		return f.Code == "body-unsupported" && f.Entity.Name == "File" && f.Severity == Lossy
	}) {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestOversizedFilesAreRefusedBeforeReading(t *testing.T) {
	file := filepath.Join(t.TempDir(), "huge.json")
	testsupport.WriteFile(t, file, "")
	if err := os.Truncate(file, 65<<20); err != nil {
		t.Fatal(err)
	}
	_, err := PlanImport(context.Background(), ImportSource{Path: file}, ImportOptions{})
	if e, ok := errors.AsType[*ImportError](err); !ok || e.Kind != ImportTooLarge {
		t.Errorf("got %v", err)
	}
}

func TestLinksInsideADirectoryAreSkippedAndReported(t *testing.T) {
	directory := t.TempDir()
	collection := filepath.Join(directory, "Linked")
	if err := os.CopyFS(collection, os.DirFS(fixtureImport("bruno-bru"))); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(directory, "secret.bru")
	testsupport.WriteFile(t, outside, "meta {\n  name: Outside\n  type: http\n}\n\nget {\n  url: https://outside.example.test\n}\n")
	if err := os.Symlink(outside, filepath.Join(collection, "Outside.bru")); err != nil {
		t.Skip("symbolic links are not available:", err)
	}
	plan := planFrom(t, ImportSource{Path: collection})
	if slices.ContainsFunc(plan.Content.Requests(), func(r model.RequestDocument) bool { return r.Name == "Outside" }) {
		t.Errorf("the link was followed")
	}
	if !hasCode(plan.Findings, "link-skipped") {
		t.Errorf("findings: %v", plan.Findings)
	}
}

func TestImportingNeverChangesTheSourceFiles(t *testing.T) {
	before := testsupport.Tree(t, fixtureImport("bruno-yml"))
	importFixture(t, "bruno-yml")
	equal(t, testsupport.Tree(t, fixtureImport("bruno-yml")), before)
}

func TestRecognizedCredentialsBecomeSecretsAndNeverAppearInFindings(t *testing.T) {
	token := "fixture-literal-token-1234567890"
	input := `{"info": {"name": "Creds", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
	 "item": [{"name": "Call", "request": {"method": "GET", "header": [{"key": "Authorization", "value": "Bearer ` + token + `"}],
	           "url": "https://user:` + token + `@a.example.test/x?api_key=` + token + `"}}]}`
	plan := planFrom(t, ImportSource{Text: input, Name: "input.json"})
	equal(t, plan.HasCredentials, true)
	call := plan.Content.Requests()[0]
	if strings.Contains(wire(call.HTTP), token) || !strings.HasPrefix(call.HTTP.Headers[0].Value, "Bearer {{") {
		t.Errorf("request: %s", wire(call.HTTP))
	}
	found := false
	for _, v := range plan.SecretValues {
		found = found || v == token
	}
	equal(t, found, true)
	if strings.Contains(reportText(plan.Findings), token) {
		t.Errorf("the findings hold the token")
	}

	// Kept as text only when chosen, and then reported.
	plain := planFrom(t, ImportSource{Text: input, Name: "c.json"}, CredentialsPlainText)
	if !strings.Contains(wire(plain.Content.Requests()[0].HTTP), token) {
		t.Errorf("plain: %s", wire(plain.Content.Requests()[0].HTTP))
	}
	if !has(plain.Findings, func(f Finding) bool { return f.Code == "credential-plain-text" && f.Severity == Security }) {
		t.Errorf("findings: %v", plain.Findings)
	}
}

// ImportPublishingTests

func TestNewCollectionIsWrittenCompleteWithoutSecretValues(t *testing.T) {
	directory := t.TempDir()
	plan := importFixture(t, "postman-v2.1.postman_collection.json")
	target := filepath.Join(directory, "Fixture Store")
	if err := CreateImported(context.Background(), plan.PrepareNewCollection("Fixture Store"), target); err != nil {
		t.Fatal(err)
	}
	equal(t, collectionOutline(t, target), wireOutline(plan.Content.Nodes))
	snapshot := read(t, target)
	equal(t, len(snapshot.Issues), 0)
	equal(t, snapshot.Manifest.Name, "Fixture Store")
	equal(t, snapshot.Manifest.Description, "Store API used by the import tests.")
	for path, content := range testsupport.Tree(t, target) {
		if strings.Contains(content, "fixture-token-value-not-real") {
			t.Errorf("the secret value is in %s", path)
		}
	}
	equal(t, testsupport.Entries(t, directory), []string{"Fixture Store"})
}

func TestAnExistingDirectoryIsNeverReplaced(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	before := testsupport.Tree(t, fixture.Root)
	plan := importFixture(t, "browser.har")
	err := CreateImported(context.Background(), plan.PrepareNewCollection("Shop"), fixture.Root)
	equal(t, storage.KindOf(err), storage.AlreadyExists)
	equal(t, testsupport.Tree(t, fixture.Root), before)
	equal(t, testsupport.Entries(t, directory), []string{"Shop"})
}

func TestCancellationLeavesNothingBehind(t *testing.T) {
	directory := t.TempDir()
	plan := importFixture(t, "bruno-yml")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err := CreateImported(ctx, plan.PrepareNewCollection("Cancelled"), filepath.Join(directory, "Cancelled"))
	if e, ok := errors.AsType[*ImportError](err); !ok || e.Kind != ImportCancelled {
		t.Errorf("got %v", err)
	}
	equal(t, testsupport.Entries(t, directory), []string{})
}

func TestFilesystemFailureLeavesNothingBehind(t *testing.T) {
	if runtime.GOOS == "windows" || os.Geteuid() == 0 {
		t.Skip("needs directory permissions that stop writing")
	}
	parent := filepath.Join(t.TempDir(), "locked")
	if err := os.Mkdir(parent, 0o500); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(parent, 0o700) })
	plan := importFixture(t, "browser.har")
	err := CreateImported(context.Background(), plan.PrepareNewCollection("X"), filepath.Join(parent, "X"))
	equal(t, storage.KindOf(err), storage.WriteFailed)
	equal(t, testsupport.Entries(t, parent), []string{})
}

func openStore(t *testing.T, root string) *storage.Store {
	t.Helper()
	store, err := storage.Open(root, storage.Options{JournalDirectory: filepath.Join(t.TempDir(), "journal")})
	if err != nil {
		t.Fatal(err)
	}
	return store
}

func conflictKinds(prepared *PreparedImport) []string {
	var out []string
	for _, c := range prepared.Conflicts {
		out = append(out, c.Kind)
	}
	return out
}

func TestImportIntoAnOpenCollectionAddsOneFolderAndReportsConflicts(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	store := openStore(t, fixture.Root)
	before := testsupport.Tree(t, fixture.Root)

	// An environment named Dev and a collection variable named base, both already present.
	plan := planFrom(t, ImportSource{Name: "users.json", Text: `{"info": {"name": "Users", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
	 "item": [{"name": "A", "request": {"method": "GET", "url": "{{base}}/a"}}, {"name": "B", "request": {"method": "GET", "url": "{{base}}/b"}}],
	 "variable": [{"key": "base", "value": "https://imported.example.test"}, {"key": "fresh", "value": "1"}]}`})
	keep := plan.Prepare(store.Snapshot(), nil, KeepExisting)
	equal(t, conflictKinds(keep), []string{"variable", "folder"})
	added, err := CommitImport(context.Background(), store, keep)
	if err != nil || added == nil {
		t.Fatal(added, err)
	}

	after := store.Snapshot()
	folder, ok := after.Folder(*added)
	if !ok || folder.Manifest.Name != "Users 2" {
		t.Fatalf("folder: %+v", folder)
	}
	equal(t, len(after.Children(added)), 2)
	equal(t, named(t, after.Manifest.Variables, "base").Value, "https://api.example.test")
	named(t, after.Manifest.Variables, "fresh")
	// Every file that was there is untouched, except the manifest that gained "fresh".
	now := testsupport.Tree(t, fixture.Root)
	for path, content := range before {
		if path != "collection.json" && now[path] != content {
			t.Errorf("%s changed", path)
		}
	}

	replace := plan.Prepare(after, nil, UseImported)
	if _, err := CommitImport(context.Background(), store, replace); err != nil {
		t.Fatal(err)
	}
	equal(t, named(t, store.Snapshot().Manifest.Variables, "base").Value, "https://imported.example.test")
}

func TestEnvironmentsAreAddedWithDistinctNamesAndFreshIDs(t *testing.T) {
	fixture := testsupport.NewExportFixture(t, t.TempDir())
	store := openStore(t, fixture.Root)
	plan := planFrom(t, ImportSource{Name: "dev.json", Text: `{"id": "` + fixture.Dev.String() +
		`", "name": "Dev", "values": [{"key": "base", "value": "https://x.test", "enabled": true}], "_postman_variable_scope": "environment"}`})
	prepared := plan.Prepare(store.Snapshot(), nil, KeepExisting)
	equal(t, conflictKinds(prepared), []string{"environment"})
	if _, err := CommitImport(context.Background(), store, prepared); err != nil {
		t.Fatal(err)
	}
	var got []string
	ids := map[model.ID]bool{}
	for _, e := range store.Snapshot().Environments {
		got = append(got, e.Document.Name)
		ids[e.ID()] = true
	}
	equal(t, got, []string{"Dev", "Prod", "Dev 2"})
	equal(t, len(ids), 3)
	if !reflect.DeepEqual(read(t, fixture.Root).Issues, []storage.Issue(nil)) {
		t.Errorf("issues: %v", read(t, fixture.Root).Issues)
	}
}

func TestImportNeverWritesThroughALinkedEnvironmentsFolder(t *testing.T) {
	directory := t.TempDir()
	fixture := testsupport.NewExportFixture(t, directory)
	elsewhere := filepath.Join(directory, "elsewhere")
	if err := os.Rename(fixture.Path("environments"), elsewhere); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, fixture.Path("environments")); err != nil {
		t.Skip("symbolic links are not available:", err)
	}
	store := openStore(t, fixture.Root)
	before := testsupport.Tree(t, elsewhere)
	plan := importFixture(t, "staging.postman_environment.json")
	if _, err := CommitImport(context.Background(), store, plan.Prepare(store.Snapshot(), nil, KeepExisting)); err == nil {
		t.Errorf("the import went through the link")
	}
	equal(t, testsupport.Tree(t, elsewhere), before)
}
