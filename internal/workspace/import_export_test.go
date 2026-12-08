package workspace

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/interchange"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
)

// Import from the app: recognized credentials go to the credential store under the destination collection
// and never into its files; a failure leaves the collection and the store as they were; a pasted curl
// command fills the editor without saving or sending. Export reads the saved files.

const importToken = "fixture-import-token-7Hq2"

const postman = `{"info": {"name": "Imported", "schema": "https://schema.getpostman.com/json/collection/v2.1.0/collection.json"},
 "item": [{"name": "A", "request": {"method": "GET", "header": [{"key": "Authorization", "value": "Bearer ` + importToken + `"}], "url": "https://a.example.test/a"}},
          {"name": "B", "request": {"method": "GET", "url": "https://a.example.test/b"}}]}`

func importPlan(t *testing.T) *interchange.ImportPlan {
	t.Helper()
	plan, err := interchange.PlanImport(context.Background(), interchange.ImportSource{Text: postman, Name: "Clipboard"}, interchange.ImportOptions{Credentials: interchange.CredentialsAsSecrets})
	if err != nil {
		t.Fatal(err)
	}
	return plan
}

func TestANewCollectionGetsItsCredentialsInTheKeychainOnly(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	id, err := w.ImportAsNewCollection(context.Background(), importPlan(t), "Imported", s.directory, false)
	if err != nil {
		t.Fatal(err)
	}
	c := w.collection(id)
	if len(c.Snapshot.Requests) != 2 || strings.Contains(allText(t, c.Path), importToken) {
		t.Fatalf("collection %+v", c.Snapshot)
	}
	i := slices.IndexFunc(c.Snapshot.Manifest.Variables, func(b model.VariableBinding) bool { return b.Secret })
	if i < 0 || s.secrets.Values()[secrets.Account(c.ID, c.Snapshot.Manifest.Variables[i].ID)] != importToken {
		t.Fatalf("stored %v", s.secrets.Values())
	}
}

func TestAFailedKeychainWriteImportsNothingIntoAnOpenCollection(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	before := allText(t, c.Path)
	prepared := importPlan(t).Prepare(*c.Snapshot, nil, interchange.KeepExisting)

	s.secrets.FailWrite = true
	if _, err := w.ImportIntoCollection(context.Background(), prepared, c.ID); err == nil {
		t.Fatal("no error")
	}
	if allText(t, c.Path) != before || len(s.secrets.Values()) != 0 || len(c.Snapshot.Requests) != 0 {
		t.Fatalf("changed: %v", s.secrets.Values())
	}
}

func TestAFailedWriteRemovesTheNewKeychainItems(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	prepared := importPlan(t).Prepare(*c.Snapshot, nil, interchange.KeepExisting)
	// Changed outside Tavo after the preview: saving the merged variables must be refused.
	manifest := filepath.Join(c.Path, "collection.json")
	external := strings.Replace(read(t, manifest), `"name" : "API"`, `"name" : "API (edited)"`, 1)
	write(t, manifest, external)

	if _, err := w.ImportIntoCollection(context.Background(), prepared, c.ID); err == nil {
		t.Fatal("no error")
	}
	if read(t, manifest) != external || len(s.secrets.Values()) != 0 || len(s.requestFiles(c)) != 0 {
		t.Fatalf("stored %v, files %v", s.secrets.Values(), s.requestFiles(c))
	}
}

func TestPastingACurlCommandFillsTheEditorWithoutSavingOrSending(t *testing.T) {
	w := newSandbox(t).model()
	e := scratch(w, "https://old.example.test")
	previous, handled := w.PasteCurl(context.Background(), e.Item, "curl -X PUT 'https://new.example.test/x?a=1' -H 'Accept: text/plain' --data-raw 'hi'")
	if !handled || previous == nil {
		t.Fatalf("not used: %q", w.alert)
	}
	want := model.HTTPRequest{
		Method: "PUT", URL: "https://new.example.test/x", Query: []model.KeyValue{row("a", "1")}, Headers: []model.KeyValue{row("Accept", "text/plain")},
		Body: model.Body{Type: model.BodyText, Text: "hi", ContentType: "application/x-www-form-urlencoded"},
	}
	if !sameRequest(e.Draft.HTTP, want) || e.Running || e.LastResult != nil || e.Saved != nil {
		t.Fatalf("draft %+v", e.Draft.HTTP)
	}
	w.EditRequest(e.Item, *previous)
	old := model.NewHTTPRequest()
	old.URL = "https://old.example.test"
	if !sameRequest(e.Draft.HTTP, old) {
		t.Fatalf("not undone %+v", e.Draft.HTTP)
	}
	if _, handled := w.PasteCurl(context.Background(), e.Item, "https://plain.example.test"); handled {
		t.Fatal("plain text was taken for a command")
	}
}

func TestUnsavedEditsAreCountedAndLeftOutOfTheExport(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	folder, ok := w.CreateFolder(c.ID, "Users", nil)
	if !ok {
		t.Fatal(w.alert)
	}
	inside := addRequest(t, w, c, "Inside", "http://localhost/inside")
	outside := addRequest(t, w, c, "Outside", "http://localhost/outside")
	w.Move(c.ID, inside.Request, &folder, 0)
	draft(w, w.editor(inside), func(d *model.RequestDocument) { d.HTTP.URL = "http://localhost/unsaved-edit" })
	w.editor(outside)

	for _, test := range []struct {
		scope interchange.Scope
		want  int
	}{
		{interchange.Scope{Kind: interchange.ScopeCollection}, 1},
		{interchange.Scope{Kind: interchange.ScopeFolder, ID: folder}, 1},
		{interchange.Scope{Kind: interchange.ScopeRequest, ID: inside.Request}, 1},
		{interchange.Scope{Kind: interchange.ScopeRequest, ID: outside.Request}, 0},
	} {
		if got := w.EditedRequestCount(c.ID, test.scope); got != test.want {
			t.Errorf("edited in %+v: %d, want %d", test.scope, got, test.want)
		}
	}

	plan, err := w.PlanExport(c.ID, interchange.Scope{Kind: interchange.ScopeFolder, ID: folder}, nil, interchange.ExportTavo, interchange.ExportOptions{})
	if err != nil {
		t.Fatal(err)
	}
	destination := s.path("Export")
	if _, err := interchange.Publish(context.Background(), plan, destination, interchange.PublishOptions{}); err != nil {
		t.Fatal(err)
	}
	exported := allText(t, destination)
	// The file escapes slashes.
	if !strings.Contains(exported, "inside") || strings.Contains(exported, "unsaved-edit") || strings.Contains(exported, "outside") {
		t.Fatalf("exported %s", exported)
	}
}

func TestSecretValuesFromTheKeychainAreNeverExported(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	token := secret("token")
	environment := createEnvironment(t, w, c, "Dev", token)
	const canary = "canary-keychain-4QQ"
	w.SetSecretValue(environmentScope(environment), c.ID, token.ID, canary)
	if s.secrets.Values()[secrets.Account(c.ID, token.ID)] != canary {
		t.Fatal("the secret is not in the store")
	}
	for _, format := range []interchange.ExportFormat{interchange.ExportTavo, interchange.ExportPostman, interchange.ExportBruno, interchange.ExportInsomnia} {
		scope := interchange.Scope{Kind: interchange.ScopeEnvironments, Environments: []model.ID{environment}}
		plan, err := w.PlanExport(c.ID, scope, nil, format, interchange.ExportOptions{})
		if err != nil {
			t.Fatal(err)
		}
		var text strings.Builder
		for _, file := range plan.Artifact.Files {
			text.Write(file.Data)
		}
		if !strings.Contains(text.String(), "token") || strings.Contains(text.String(), canary) {
			t.Errorf("%v: %s", format, text.String())
		}
	}
}
