package storage

import (
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

var (
	collectionID = model.MustParseID("0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F")
	requestID    = model.MustParseID("E452DF96-94C7-4667-B746-4B98C21E2211")
)

func listUsers() model.RequestDocument {
	return model.RequestDocument{ID: requestID, Name: "List users", Auth: model.Auth{Type: model.AuthInherit}, HTTP: model.HTTPRequest{
		Method: "GET", URL: "http://127.0.0.1:8080/v1/users",
		Query:   []model.KeyValue{{Name: "limit", Value: "20", Enabled: true}, {Name: "tag", Value: "a", Enabled: false}},
		Headers: []model.KeyValue{{Name: "Accept", Value: "application/json", Enabled: true}},
		Body:    model.Body{Type: model.BodyNone},
	}}
}

func request(name, url string) model.RequestDocument {
	h := model.NewHTTPRequest()
	h.URL = url
	return model.RequestDocument{ID: model.NewID(), Name: name, Auth: model.Auth{Type: model.AuthInherit}, HTTP: h}
}

// newCollection creates a collection named API at <temp>/api.
func newCollection(t *testing.T) (*Store, string) {
	t.Helper()
	root := filepath.Join(t.TempDir(), "api")
	store, err := Create(root, "API", model.NewID(), Options{})
	if err != nil {
		t.Fatal(err)
	}
	return store, store.Root()
}

func open(t *testing.T, root string) *Store {
	t.Helper()
	store, err := Open(root, Options{})
	if err != nil {
		t.Fatal(err)
	}
	return store
}

func writeTestFile(t *testing.T, root, rel, contents string) {
	t.Helper()
	path := filepath.Join(root, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(contents), 0o644); err != nil {
		t.Fatal(err)
	}
}

func readTestFile(t *testing.T, root, rel string) string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(root, filepath.FromSlash(rel)))
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func mustSave(t *testing.T, store *Store, doc model.RequestDocument, options SaveOptions) RequestEntry {
	t.Helper()
	entry, err := store.SaveRequest(doc, options)
	if err != nil {
		t.Fatal(err)
	}
	return entry
}

func wantKind(t *testing.T, err error, kind ErrorKind, path string) {
	t.Helper()
	if !errors.Is(err, &Error{Kind: kind, Path: path}) {
		t.Fatalf("got %v, want %s at %q", err, kind, path)
	}
}

// MARK: Format

func TestSavedFilesHaveTheCanonicalFormat(t *testing.T) {
	root := filepath.Join(t.TempDir(), "identity-api")
	store, err := Create(root, "Identity API", collectionID, Options{})
	if err != nil {
		t.Fatal(err)
	}
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	if entry.RelativePath != "list-users.request.json" {
		t.Errorf("path %q", entry.RelativePath)
	}
	want, _ := model.MarshalCollection(model.CollectionManifest{ID: collectionID, Name: "Identity API", Auth: model.Auth{Type: model.AuthNone}})
	if got := readTestFile(t, root, "collection.json"); got != string(want) {
		t.Errorf("collection.json\n%s", got)
	}
	doc := listUsers()
	doc.Order = 1024
	want, _ = model.MarshalRequest(doc)
	if got := readTestFile(t, root, entry.RelativePath); got != string(want) {
		t.Errorf("request\n%s", got)
	}
}

// MARK: Round trip and order

func TestSavedRequestReopensIdentically(t *testing.T) {
	store, root := newCollection(t)
	doc := request("Create — “ünïcode” order", "http://127.0.0.1:8080/orders")
	doc.HTTP.Method = "POST"
	doc.HTTP.Query = []model.KeyValue{{Name: "a", Value: "1", Enabled: true}, {Name: "a", Value: "2", Enabled: true}, {Name: "off", Value: "x"}}
	doc.HTTP.Body = model.Body{Type: model.BodyText, Text: "{\n  \"emoji\": \"🙂\"\n}", ContentType: "application/json"}
	saved := mustSave(t, store, doc, SaveOptions{})
	reopened := open(t, root).Snapshot()
	got, ok := reopened.Request(doc.ID)
	if !ok || !reflect.DeepEqual(got.Document, saved.Document) {
		t.Errorf("got %+v", got.Document)
	}
}

func TestNewRequestsAppearAfterExistingOnes(t *testing.T) {
	store, root := newCollection(t)
	for _, name := range []string{"Zulu", "Alpha", "Mike"} {
		mustSave(t, store, request(name, "http://x/"), SaveOptions{})
	}
	snapshot := open(t, root).Snapshot()
	var names []string
	for _, n := range snapshot.Children(nil) {
		names = append(names, n.Request.Document.Name)
	}
	if !slices.Equal(names, []string{"Zulu", "Alpha", "Mike"}) {
		t.Errorf("got %v", names)
	}
}

func TestRequestsInFoldersLoadUnderTheirFolderAndSaveIntoIt(t *testing.T) {
	_, root := newCollection(t)
	folderID := model.NewID()
	writeTestFile(t, root, "users/folder.json", `{"schemaVersion": 1, "id": "`+folderID.String()+`", "name": "Users", "order": 2048}`)
	writeTestFile(t, root, "users/list.request.json", `{"schemaVersion": 1, "id": "`+requestID.String()+`", "name": "List", "protocol": "http"}`)
	os.MkdirAll(filepath.Join(root, "environments"), 0o755)

	store := open(t, root)
	added := mustSave(t, store, request("Create", "http://x/"), SaveOptions{In: &folderID})
	if added.RelativePath != "users/create.request.json" {
		t.Errorf("path %q", added.RelativePath)
	}
	snapshot := open(t, root).Snapshot()
	if len(snapshot.Folders) != 1 || snapshot.Folders[0].Manifest.Name != "Users" {
		t.Errorf("folders %+v", snapshot.Folders)
	}
	children := snapshot.Children(&folderID)
	if len(children) != 2 || children[0].ID() != requestID || children[1].ID() != added.ID() {
		t.Errorf("children of folder: %v", children)
	}
	if top := snapshot.Children(nil); len(top) != 1 || top[0].ID() != folderID {
		t.Errorf("root children: %v", top)
	}
}

// MARK: Never overwrite or discard

func TestExternalEditIsNotOverwritten(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	external := strings.ReplaceAll(readTestFile(t, root, entry.RelativePath), "List users", "Edited elsewhere")
	writeTestFile(t, root, entry.RelativePath, external)

	edited := listUsers()
	edited.Name = "Edited in Tavo"
	_, err := store.SaveRequest(edited, SaveOptions{})
	wantKind(t, err, ModifiedExternally, entry.RelativePath)
	if readTestFile(t, root, entry.RelativePath) != external {
		t.Error("the external edit was overwritten")
	}
}

func TestExternallyDeletedFileIsReportedNotRecreated(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	os.Remove(filepath.Join(root, entry.RelativePath))
	_, err := store.SaveRequest(listUsers(), SaveOptions{})
	wantKind(t, err, Missing, entry.RelativePath)
	if _, err := os.Stat(filepath.Join(root, entry.RelativePath)); err == nil {
		t.Error("the file was recreated")
	}
}

func TestUnreadableFilesAreReportedLeftUntouchedAndDoNotBlockTheRest(t *testing.T) {
	cases := map[string]string{
		"malformed JSON":         `{"schemaVersion": 1, "id": `,
		"newer schema":           `{"schemaVersion": 2, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}`,
		"missing schema version": `{"id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http"}`,
		"unsupported protocol":   `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "grpc"}`,
		"unsupported body":       `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "http": {"body": {"type": "multipart"}}}`,
		"unsupported auth":       `{"schemaVersion": 1, "id": "E452DF96-94C7-4667-B746-4B98C21E2211", "protocol": "http", "auth": {"type": "oauth2"}}`,
		"not an object":          `[]`,
	}
	for name, contents := range cases {
		t.Run(name, func(t *testing.T) {
			store, root := newCollection(t)
			good := mustSave(t, store, request("Good", "http://x/"), SaveOptions{})
			writeTestFile(t, root, "bad.request.json", contents)

			reopened := open(t, root)
			snapshot := reopened.Snapshot()
			if len(snapshot.Requests) != 1 || snapshot.Requests[0].ID() != good.ID() {
				t.Errorf("requests %+v", snapshot.Requests)
			}
			if len(snapshot.Issues) != 1 || snapshot.Issues[0].Path != "bad.request.json" {
				t.Errorf("issues %+v", snapshot.Issues)
			}
			renamed := good.Document
			renamed.Name = "Still good"
			mustSave(t, reopened, renamed, SaveOptions{})
			if readTestFile(t, root, "bad.request.json") != contents {
				t.Error("the unreadable file was changed")
			}
		})
	}
}

func TestUnknownFieldsMakeTheFileReadOnlyAndUnsendable(t *testing.T) {
	_, root := newCollection(t)
	contents := `{"schemaVersion": 1, "id": "` + requestID.String() + `", "protocol": "http", "http": {"url": "http://x/", "settings": {"timeout": 5}}, "docs": "kept"}`
	writeTestFile(t, root, "future.request.json", contents)

	store := open(t, root)
	snapshot := store.Snapshot()
	entry, _ := snapshot.Request(requestID)
	if entry.Restriction == nil || !slices.Equal(entry.Restriction.Keys, []string{"docs", "http.settings"}) || entry.CanSend() {
		t.Errorf("restriction %+v", entry.Restriction)
	}
	_, err := store.SaveRequest(entry.Document, SaveOptions{})
	wantKind(t, err, ReadOnly, "future.request.json")
	if readTestFile(t, root, "future.request.json") != contents {
		t.Error("the file was rewritten")
	}
}

func TestDuplicateIDsAreReadOnlyAndReported(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	writeTestFile(t, root, "copy.request.json", readTestFile(t, root, entry.RelativePath))

	reopened := open(t, root)
	snapshot := reopened.Snapshot()
	if len(snapshot.Requests) != 2 || snapshot.Requests[0].Restriction != restrictDuplicateID || snapshot.Requests[1].Restriction != restrictDuplicateID {
		t.Errorf("requests %+v", snapshot.Requests)
	}
	var paths []string
	for _, i := range snapshot.Issues {
		paths = append(paths, i.Path)
	}
	if !slices.Equal(paths, []string{"copy.request.json", "list-users.request.json"}) {
		t.Errorf("issues %v", paths)
	}
	if _, err := reopened.SaveRequest(listUsers(), SaveOptions{}); KindOf(err) != ReadOnly {
		t.Errorf("save: %v", err)
	}
}

func TestSymbolicLinkOutsideTheCollectionIsNotFollowed(t *testing.T) {
	_, root := newCollection(t)
	directory := filepath.Dir(root)
	outside := filepath.Join(directory, "outside.request.json")
	contents := `{"schemaVersion": 1, "id": "` + requestID.String() + `", "protocol": "http"}`
	os.WriteFile(outside, []byte(contents), 0o644)
	os.Symlink(outside, filepath.Join(root, "link.request.json"))
	os.Symlink(directory, filepath.Join(root, "linked-folder"))

	snapshot := open(t, root).Snapshot()
	if len(snapshot.Requests) != 0 {
		t.Errorf("requests %+v", snapshot.Requests)
	}
	var paths []string
	for _, i := range snapshot.Issues {
		paths = append(paths, i.Path)
	}
	if !slices.Equal(paths, []string{"link.request.json", "linked-folder"}) {
		t.Errorf("issues %v", paths)
	}
}

func TestSymbolicLinkInsideTheCollectionIsReadOnly(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	os.Rename(filepath.Join(root, entry.RelativePath), filepath.Join(root, "real.json"))
	link := filepath.Join(root, "alias.request.json")
	os.Symlink("real.json", link)

	reopened := open(t, root)
	snapshot := reopened.Snapshot()
	if got, _ := snapshot.Request(requestID); got.Restriction != restrictSymbolicLink {
		t.Errorf("restriction %+v", got.Restriction)
	}
	if _, err := reopened.SaveRequest(listUsers(), SaveOptions{}); KindOf(err) != ReadOnly {
		t.Errorf("save: %v", err)
	}
	if target, _ := os.Readlink(link); target != "real.json" {
		t.Errorf("link now points to %q", target)
	}
}

// MARK: Credentials

func TestCredentialValuesAreRefusedUnlessExplicitlyAllowed(t *testing.T) {
	store, root := newCollection(t)
	doc := request("Me", "http://x/me")
	doc.HTTP.Query = []model.KeyValue{{Name: "access_token", Value: "test-query-token", Enabled: true}, {Name: "page", Value: "1", Enabled: true}}
	doc.HTTP.Headers = []model.KeyValue{{Name: "Authorization", Value: "Bearer test-token", Enabled: true}, {Name: "X-Api-Key", Enabled: true}}

	_, err := store.SaveRequest(doc, SaveOptions{})
	if e, ok := errors.AsType[*Error](err); !ok || e.Kind != ContainsSensitiveValues ||
		!slices.Equal(e.Names, []string{"Authorization (header)", "access_token (query parameter)"}) {
		t.Fatalf("got %v", err)
	}
	if names := directoryNames(root); len(names) != 1 || !names["collection.json"] {
		t.Errorf("something was written: %v", names)
	}

	stripped := doc
	stripped.HTTP = doc.HTTP.RemovingSensitiveValues()
	entry := mustSave(t, store, stripped, SaveOptions{})
	saved := readTestFile(t, root, entry.RelativePath)
	if strings.Contains(saved, "test-token") || strings.Contains(saved, "test-query-token") || !strings.Contains(saved, "Authorization") || !strings.Contains(saved, `"page"`) {
		t.Errorf("saved:\n%s", saved)
	}
	mustSave(t, store, doc, SaveOptions{AllowSensitiveValues: true})
	if !strings.Contains(readTestFile(t, root, entry.RelativePath), "Bearer test-token") {
		t.Error("an allowed credential was not written")
	}
}

func TestCredentialRowsBuiltFromVariablesSaveWithoutAPrompt(t *testing.T) {
	cases := map[string]bool{
		"Bearer {{token}}": false, "{{token}}": false, "Basic {{user}}{{password}}": false,
		"Bearer abc123{{suffix}}": true, "Bearer abc123": true, `\{{token}}`: true,
	}
	for value, refused := range cases {
		store, _ := newCollection(t)
		doc := request("R", "http://x/")
		doc.HTTP.Headers = []model.KeyValue{{Name: "Authorization", Value: value, Enabled: true}}
		_, err := store.SaveRequest(doc, SaveOptions{})
		if refused != (KindOf(err) == ContainsSensitiveValues) {
			t.Errorf("%q: got %v, refused should be %v", value, err, refused)
		}
	}
}

// MARK: File names and creation

func TestRequestNamesBecomeSafeFileNames(t *testing.T) {
	cases := map[string]string{
		"../../etc/passwd":       "etc-passwd.request.json",
		"":                       "request.request.json",
		".hidden":                "hidden.request.json",
		"Ünïcödé Ñame":           "unicode-name.request.json",
		"collection":             "collection.request.json",
		`a/b\c:d`:                "a-b-c-d.request.json",
		strings.Repeat("x", 200): strings.Repeat("x", 64) + ".request.json",
	}
	for name, want := range cases {
		store, root := newCollection(t)
		entry := mustSave(t, store, request(name, "http://x/"), SaveOptions{})
		if entry.RelativePath != want {
			t.Errorf("%q: got %q, want %q", name, entry.RelativePath, want)
		}
		if got, _ := open(t, root).Snapshot().Request(entry.ID()); got.Document.Name != name {
			t.Errorf("%q: reopened name %q", name, got.Document.Name)
		}
	}
}

func TestNamesDifferingOnlyInCaseGetDistinctFiles(t *testing.T) {
	store, root := newCollection(t)
	first := mustSave(t, store, request("List Users", "http://x/1"), SaveOptions{})
	second := mustSave(t, store, request("list users", "http://x/2"), SaveOptions{})
	if first.RelativePath == second.RelativePath || len(open(t, root).Snapshot().Requests) != 2 {
		t.Errorf("%q %q", first.RelativePath, second.RelativePath)
	}
}

func TestCreatingOverAnExistingDirectoryFails(t *testing.T) {
	directory := t.TempDir()
	root := filepath.Join(directory, "api")
	writeTestFile(t, root, "notes.txt", "keep")
	_, err := Create(root, "API", model.NewID(), Options{})
	wantKind(t, err, AlreadyExists, root)
	if names := directoryNames(root); len(names) != 1 || !names["notes.txt"] {
		t.Errorf("api holds %v", names)
	}
	if names := directoryNames(directory); len(names) != 1 || !names["api"] {
		t.Errorf("parent holds %v", names)
	}
}

func TestOpeningAFolderWithoutManifestFails(t *testing.T) {
	_, err := Open(t.TempDir(), Options{})
	if KindOf(err) != NotACollection {
		t.Errorf("got %v", err)
	}
}

func TestOpeningNeverDeletesHiddenFiles(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	committed := readTestFile(t, root, entry.RelativePath)
	// One looks like an interrupted Tavo save, one is the user's own file that happens to share the suffix.
	leftover := ".list-users.request.json." + model.NewID().String() + ".tavo-tmp"
	writeTestFile(t, root, leftover, "{ half writ")
	writeTestFile(t, root, ".notes.tavo-tmp", "my notes")

	snapshot := open(t, root).Snapshot()
	if got, _ := snapshot.Request(requestID); !reflect.DeepEqual(got.Document, entry.Document) || len(snapshot.Issues) != 0 {
		t.Errorf("snapshot %+v", snapshot)
	}
	if readTestFile(t, root, ".notes.tavo-tmp") != "my notes" || readTestFile(t, root, leftover) != "{ half writ" || readTestFile(t, root, entry.RelativePath) != committed {
		t.Error("a file was changed")
	}
}

// MARK: Permissions

func permissions(t *testing.T, path string) os.FileMode {
	t.Helper()
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return info.Mode().Perm()
}

func TestNewFilesAreReadableOnlyByTheOwner(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	if p := permissions(t, filepath.Join(root, "collection.json")); p != 0o600 {
		t.Errorf("collection.json %o", p)
	}
	if p := permissions(t, filepath.Join(root, entry.RelativePath)); p != 0o600 {
		t.Errorf("request %o", p)
	}
}

func TestSavingKeepsTheReplacedFilesPermissions(t *testing.T) {
	for _, mode := range []os.FileMode{0o600, 0o640, 0o644} {
		store, root := newCollection(t)
		entry := mustSave(t, store, listUsers(), SaveOptions{})
		file := filepath.Join(root, entry.RelativePath)
		os.Chmod(file, mode)
		edited := listUsers()
		edited.HTTP.Headers = append(edited.HTTP.Headers, model.KeyValue{Name: "Authorization", Value: "Bearer kept-on-purpose", Enabled: true})
		mustSave(t, store, edited, SaveOptions{AllowSensitiveValues: true})
		if !strings.Contains(readTestFile(t, root, entry.RelativePath), "kept-on-purpose") || permissions(t, file) != mode {
			t.Errorf("mode %o: now %o", mode, permissions(t, file))
		}
	}
}

// MARK: Environments

var (
	environmentID = model.MustParseID("5C1D7E2A-8B3F-4A6E-9D0C-2F4B6A8C0E1D")
	bindingIDs    = []model.ID{model.MustParseID("11111111-2222-4333-8444-555555555555"), model.MustParseID("66666666-7777-4888-9999-AAAAAAAAAAAA")}
)

func TestEnvironmentFilesHaveTheCanonicalFormatAndOmitSecretValues(t *testing.T) {
	store, root := newCollection(t)
	entry, err := store.SaveEnvironment(model.EnvironmentDocument{ID: environmentID, Name: "Staging", Variables: []model.VariableBinding{
		{ID: bindingIDs[0], Name: "base_url", Value: "https://staging.example.test", Enabled: true},
		{ID: bindingIDs[1], Name: "token", Secret: true, Enabled: true, Description: "Personal token"},
	}}, SaveOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if entry.RelativePath != "environments/staging.env.json" {
		t.Errorf("path %q", entry.RelativePath)
	}
	want := `{
  "confirmBeforeSending" : false,
  "id" : "5C1D7E2A-8B3F-4A6E-9D0C-2F4B6A8C0E1D",
  "name" : "Staging",
  "order" : 1024,
  "schemaVersion" : 1,
  "variables" : [
    {
      "description" : "",
      "enabled" : true,
      "id" : "11111111-2222-4333-8444-555555555555",
      "name" : "base_url",
      "secret" : false,
      "value" : "https://staging.example.test"
    },
    {
      "description" : "Personal token",
      "enabled" : true,
      "id" : "66666666-7777-4888-9999-AAAAAAAAAAAA",
      "name" : "token",
      "secret" : true
    }
  ]
}
`
	if got := readTestFile(t, root, entry.RelativePath); got != want {
		t.Errorf("got\n%s", got)
	}
	if envs := open(t, root).Snapshot().Environments; len(envs) != 1 || !reflect.DeepEqual(envs[0].Document, entry.Document) {
		t.Errorf("reopened %+v", envs)
	}
}

func TestTheSameVariableNameCanBeEditedIndependentlyInEachEnvironment(t *testing.T) {
	store, root := newCollection(t)
	for _, env := range [][2]string{{"Dev", "https://dev.example.test"}, {"QA", "https://qa.example.test"}, {"Prod", "https://prod.example.test"}} {
		if _, err := store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: env[0], Variables: []model.VariableBinding{{ID: model.NewID(), Name: "HOST", Value: env[1], Enabled: true}}}, SaveOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	var qa EnvironmentEntry
	for _, e := range store.Snapshot().Environments {
		if e.Document.Name == "QA" {
			qa = e
		}
	}
	doc := qa.Document
	doc.Variables = slices.Clone(doc.Variables)
	doc.Variables[0].Value = "https://new-qa.example.test"
	if _, err := store.SaveEnvironment(doc, SaveOptions{BasedOn: qa.Fingerprint}); err != nil {
		t.Fatal(err)
	}
	values := map[string]string{}
	for _, e := range open(t, root).Snapshot().Environments {
		values[e.Document.Name] = e.Document.Variables[0].Value
	}
	if values["Dev"] != "https://dev.example.test" || values["QA"] != "https://new-qa.example.test" || values["Prod"] != "https://prod.example.test" {
		t.Errorf("got %v", values)
	}
}

func TestASecretWithAValueInTheFileIsReadOnly(t *testing.T) {
	_, root := newCollection(t)
	writeTestFile(t, root, "environments/prod.env.json", `{"schemaVersion": 1, "id": "`+environmentID.String()+`", "name": "Prod", "variables": [{"id": "`+bindingIDs[0].String()+`", "name": "token", "secret": true, "value": "leaked"}]}`)
	store := open(t, root)
	entry := store.Snapshot().Environments[0]
	if entry.Restriction == nil || !slices.Equal(entry.Restriction.Keys, []string{"variables[0].value"}) {
		t.Errorf("restriction %+v", entry.Restriction)
	}
	if _, err := store.SaveEnvironment(entry.Document, SaveOptions{}); KindOf(err) != ReadOnly {
		t.Errorf("save: %v", err)
	}
}

func TestCredentialLikeVariablesAreRefusedUnlessAllowedAndOnlyWhenNew(t *testing.T) {
	store, _ := newCollection(t)
	env := model.EnvironmentDocument{ID: model.NewID(), Name: "Dev", Variables: []model.VariableBinding{{ID: model.NewID(), Name: "api_token", Value: "abc", Enabled: true}}}
	_, err := store.SaveEnvironment(env, SaveOptions{})
	if e, ok := errors.AsType[*Error](err); !ok || e.Kind != ContainsSensitiveValues || !slices.Equal(e.Names, []string{"api_token"}) {
		t.Fatalf("got %v", err)
	}
	if len(store.Snapshot().Environments) != 0 {
		t.Error("the environment was written")
	}
	saved, err := store.SaveEnvironment(env, SaveOptions{AllowSensitiveValues: true})
	if err != nil {
		t.Fatal(err)
	}
	// A value already in the file is not asked about again when something else changes.
	env = saved.Document
	env.Variables = append(slices.Clone(env.Variables), model.VariableBinding{ID: model.NewID(), Name: "base_url", Value: "http://localhost", Enabled: true})
	if _, err := store.SaveEnvironment(env, SaveOptions{}); err != nil {
		t.Errorf("unchanged credential was asked about again: %v", err)
	}

	manifest := store.Snapshot().Manifest
	manifest.Variables = []model.VariableBinding{{ID: model.NewID(), Name: "password", Value: "pw", Enabled: true}}
	if _, err := store.SaveManifest(manifest, SaveOptions{}); KindOf(err) != ContainsSensitiveValues {
		t.Errorf("manifest: %v", err)
	}
	manifest.Variables[0] = model.VariableBinding{ID: manifest.Variables[0].ID, Name: "password", Secret: true, Enabled: true}
	if _, err := store.SaveManifest(manifest, SaveOptions{}); err != nil {
		t.Errorf("a secret binding was refused: %v", err)
	}
}

func TestAFolderNamedEnvironmentsIsReportedNotLoaded(t *testing.T) {
	_, root := newCollection(t)
	writeTestFile(t, root, "environments/folder.json", `{"schemaVersion": 1, "id": "`+model.NewID().String()+`", "name": "Environments"}`)
	snapshot := open(t, root).Snapshot()
	if len(snapshot.Folders) != 0 || len(snapshot.Issues) != 1 || snapshot.Issues[0].Path != "environments" {
		t.Errorf("snapshot %+v", snapshot)
	}
}

// MARK: Reload and fingerprints

// Regression: after a reload absorbs an external edit, a save based on the version the editor started
// from must still be refused.
func TestASaveBasedOnAnOlderVersionIsRefusedAfterReload(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, request("Health", "http://x/health"), SaveOptions{})
	external := strings.ReplaceAll(readTestFile(t, root, entry.RelativePath), "Health", "Edited elsewhere")
	writeTestFile(t, root, entry.RelativePath, external)
	if _, err := store.Reload(); err != nil {
		t.Fatal(err)
	}
	edited := entry.Document
	edited.Name = "Edited in Tavo"
	_, err := store.SaveRequest(edited, SaveOptions{BasedOn: entry.Fingerprint})
	wantKind(t, err, ModifiedExternally, entry.RelativePath)
	if readTestFile(t, root, entry.RelativePath) != external {
		t.Error("the external edit was overwritten")
	}
}

func TestReloadingAfterOwnWritesChangesNothing(t *testing.T) {
	store, _ := newCollection(t)
	mustSave(t, store, request("A", "http://x/"), SaveOptions{})
	if _, err := store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: "Dev"}, SaveOptions{}); err != nil {
		t.Fatal(err)
	}
	before := store.Snapshot()
	after, err := store.Reload()
	if err != nil || !reflect.DeepEqual(before, after) {
		t.Errorf("reload changed the snapshot: %v\nbefore %+v\nafter  %+v", err, before, after)
	}
}

func TestACheckoutLikeBatchOfChangesIsPickedUp(t *testing.T) {
	store, root := newCollection(t)
	kept := mustSave(t, store, request("Kept", "http://x/"), SaveOptions{})
	changed := mustSave(t, store, request("Changed", "http://x/"), SaveOptions{})
	removed := mustSave(t, store, request("Removed", "http://x/"), SaveOptions{})

	os.Remove(filepath.Join(root, removed.RelativePath))
	os.Rename(filepath.Join(root, kept.RelativePath), filepath.Join(root, "renamed.request.json"))
	writeTestFile(t, root, changed.RelativePath, strings.ReplaceAll(readTestFile(t, root, changed.RelativePath), "http://x/", "http://y/"))
	writeTestFile(t, root, "added.request.json", `{"schemaVersion": 1, "id": "`+model.NewID().String()+`", "name": "Added", "protocol": "http"}`)

	snapshot, err := store.Reload()
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, r := range snapshot.Requests {
		names = append(names, r.Document.Name)
	}
	slices.Sort(names)
	if !slices.Equal(names, []string{"Added", "Changed", "Kept"}) {
		t.Errorf("names %v", names)
	}
	k, _ := snapshot.Request(kept.ID())
	c, _ := snapshot.Request(changed.ID())
	if k.RelativePath != "renamed.request.json" || k.Fingerprint != kept.Fingerprint || c.Document.HTTP.URL != "http://y/" || c.Fingerprint == changed.Fingerprint {
		t.Errorf("kept %+v changed %+v", k, c)
	}
}

func TestAFileEmptiedMidWriteIsReportedNotTreatedAsDeleted(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, request("A", "http://x/"), SaveOptions{})
	writeTestFile(t, root, entry.RelativePath, "")
	snapshot, err := store.Reload()
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := snapshot.Request(entry.ID()); ok || len(snapshot.Issues) != 1 || snapshot.Issues[0].Path != entry.RelativePath {
		t.Errorf("snapshot %+v", snapshot)
	}
}

// Opening a collection the Swift app wrote and saving it unchanged must not change a byte.
func TestSavingUnchangedDocumentsKeepsTheirBytes(t *testing.T) {
	store, root := newCollection(t)
	entry := mustSave(t, store, listUsers(), SaveOptions{})
	before := readTestFile(t, root, entry.RelativePath)
	reopened := open(t, root)
	snapshot := reopened.Snapshot()
	got, _ := snapshot.Request(requestID)
	mustSave(t, reopened, got.Document, SaveOptions{})
	if readTestFile(t, root, entry.RelativePath) != before {
		t.Error("an unchanged save changed the file")
	}
}
