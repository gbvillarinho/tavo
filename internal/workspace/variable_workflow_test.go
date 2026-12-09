package workspace

import (
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// Environments, variables and secrets, driven through the model the views use. Secret values live in the
// sandbox's in-memory store; requests go to a loopback server.

var collectionScope = Scope{Kind: ScopeCollection}

func environmentScope(id model.ID) Scope { return Scope{Kind: ScopeEnvironment, Environment: id} }

func createEnvironment(t *testing.T, w *Workspace, c *Collection, name string, bindings ...model.VariableBinding) model.ID {
	t.Helper()
	id, ok := w.CreateEnvironment(c.ID, name, bindings)
	if !ok {
		t.Fatalf("environment not created: %+v", w.variablePrompt)
	}
	return id
}

func saveBindings(t *testing.T, w *Workspace, c *Collection, bindings ...model.VariableBinding) {
	t.Helper()
	if !w.SaveBindings(collectionScope, c.ID, bindings, AskCredentials) {
		t.Fatalf("variables not saved: %+v", w.variablePrompt)
	}
}

func problemText(e *Editor) string {
	var text []string
	for _, p := range e.SendProblems {
		text = append(text, p.Error())
	}
	return strings.Join(text, " ")
}

func TestEachSendKeepsTheEnvironmentItStartedWith(t *testing.T) {
	s := newSandbox(t)
	server := testsupport.NewServer(t, nil)
	w := s.model()
	c := s.collection(w, "API")
	staging := createEnvironment(t, w, c, "Staging", literal("stage", "staging"))
	production := createEnvironment(t, w, c, "Production", literal("stage", "production"))
	w.SelectEnvironment(c.ID, &staging)
	item := addRequest(t, w, c, "Health", server.URL+"/{{stage}}")
	e := w.editor(item)

	done := w.Send(item, false)
	// Switched (in any window) while the request is on its way.
	w.SelectEnvironment(c.ID, &production)
	wait(t, done)
	if !slices.Equal(targets(server), []string{"/staging"}) || e.LastResult.Environment != "Staging" {
		t.Fatalf("targets %v, environment %q", targets(server), e.LastResult.Environment)
	}
	send(t, w, item)
	if !slices.Equal(targets(server), []string{"/staging", "/production"}) || e.LastResult.Environment != "Production" {
		t.Fatalf("targets %v, environment %q", targets(server), e.LastResult.Environment)
	}
}

func TestADynamicValueIsGeneratedOncePerSendAndShownAsSent(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/items/{{$uuid}}")
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Headers = []model.KeyValue{row("X-Request-ID", "{{$uuid}}")} })

	send(t, w, e.Item)
	sent := server.Requests()[0]
	id := sent.Values("X-Request-ID")[0]
	if _, err := model.ParseID(id); err != nil {
		t.Fatalf("id %q: %v", id, err)
	}
	if sent.Target != "/items/"+id || e.LastResult.Resolution.Display.URL != server.URL+"/items/"+id {
		t.Fatalf("target %q, shown %q", sent.Target, e.LastResult.Resolution.Display.URL)
	}
	send(t, w, e.Item)
	if server.Requests()[1].Values("X-Request-ID")[0] == id {
		t.Fatal("the same value was sent twice")
	}
}

func TestAnUnresolvedVariableBlocksSendAndSaysWhich(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/{{tenant}}")
	if w.Send(e.Item, false) != nil {
		t.Fatal("sent")
	}
	if !strings.Contains(problemText(e), "tenant") || len(server.Requests()) != 0 || e.LastResult != nil {
		t.Fatalf("problems %q", problemText(e))
	}
}

func TestASecretNotSetOnThisMacBlocksUntilItsValueIsSet(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	// As a teammate's clone has it: the binding is shared, its value is not.
	token := secret("token")
	saveBindings(t, w, c, token)
	item := addRequest(t, w, c, "Me", server.URL+"/me", row("Authorization", "Bearer {{token}}"))
	e := w.editor(item)

	if w.Send(item, false) != nil || !strings.Contains(problemText(e), "token") || len(server.Requests()) != 0 {
		t.Fatalf("problems %q", problemText(e))
	}
	w.SetSecretValue(collectionScope, c.ID, token.ID, "t0k3n-value")
	send(t, w, item)
	if got := server.Requests()[0].Values("Authorization"); !slices.Equal(got, []string{"Bearer t0k3n-value"}) {
		t.Fatalf("sent %v", got)
	}
	if strings.Contains(e.LastResult.Resolution.Redact("Bearer t0k3n-value"), "t0k3n-value") || strings.Contains(allText(t, s.directory), "t0k3n-value") {
		t.Fatal("the secret is shown or on disk")
	}
}

func TestMarkingAVariableSecretMovesItsValueToTheKeychain(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	manifest := filepath.Join(c.Path, "collection.json")
	key := literal("api_key", "k-123456")
	// Asked first; nothing is written until the user chooses.
	if w.SaveBindings(collectionScope, c.ID, []model.VariableBinding{key}, AskCredentials) {
		t.Fatal("saved without asking")
	}
	if w.variablePrompt.Kind != PromptSensitive || !slices.Equal(w.variablePrompt.Names, []string{"api_key"}) || strings.Contains(read(t, manifest), "k-123456") {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}
	if !w.SaveBindings(collectionScope, c.ID, []model.VariableBinding{key}, PlainTextAnyway) || !strings.Contains(read(t, manifest), "k-123456") {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}

	if !w.MakeSecret(collectionScope, c.ID, w.bindings(collectionScope, c), []model.ID{key.ID}) {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}
	stored := s.secrets.Values()
	if strings.Contains(read(t, manifest), "k-123456") || len(stored) != 1 || stored[secrets.Account(c.ID, key.ID)] != "k-123456" {
		t.Fatalf("stored %v", stored)
	}
	if !w.bindings(collectionScope, c)[0].Secret || w.variablePrompt.Kind != PromptNotice || !strings.Contains(w.variablePrompt.Message, "Git") {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}
}

func TestAFailedKeychainWriteChangesNothing(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	manifest := filepath.Join(c.Path, "collection.json")
	key := literal("api_key", "k-123456")
	w.SaveBindings(collectionScope, c.ID, []model.VariableBinding{key}, PlainTextAnyway)
	before := read(t, manifest)

	s.secrets.FailWrite = true
	if w.MakeSecret(collectionScope, c.ID, w.bindings(collectionScope, c), []model.ID{key.ID}) {
		t.Fatal("reported success")
	}
	if read(t, manifest) != before || w.bindings(collectionScope, c)[0].Value != "k-123456" || len(s.secrets.Values()) != 0 {
		t.Fatalf("changed: %v", s.secrets.Values())
	}
}

func TestAFileConflictAfterTheKeychainWriteRemovesTheNewKeychainItem(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	manifest := filepath.Join(c.Path, "collection.json")
	key := literal("api_key", "k-123456")
	w.SaveBindings(collectionScope, c.ID, []model.VariableBinding{key}, PlainTextAnyway)
	bindings := w.bindings(collectionScope, c)
	external := strings.Replace(read(t, manifest), `"name" : "API"`, `"name" : "API (edited elsewhere)"`, 1)
	write(t, manifest, external)

	if w.MakeSecret(collectionScope, c.ID, bindings, []model.ID{key.ID}) {
		t.Fatal("reported success")
	}
	if read(t, manifest) != external || len(s.secrets.Values()) != 0 {
		t.Fatalf("stored %v", s.secrets.Values())
	}
	// The model shows the version on disk.
	if c.Snapshot.Manifest.Name != "API (edited elsewhere)" {
		t.Fatalf("name %q", c.Snapshot.Manifest.Name)
	}
}

func TestALocalValueIsSentButNeverWrittenToTheCollection(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	user := literal("user", "shared")
	saveBindings(t, w, c, user)
	item := addRequest(t, w, c, "Me", server.URL+"/me?u={{user}}")
	shared := allText(t, c.Path)

	mine := "mine"
	w.SetOverride(c.ID, user, &mine, AskCredentials)
	send(t, w, item)
	if server.Requests()[0].Target != "/me?u=mine" || allText(t, c.Path) != shared {
		t.Fatalf("target %q", server.Requests()[0].Target)
	}

	// A credential-looking local value is asked about first.
	token, value := literal("api_token", ""), "abc123def"
	w.SetOverride(c.ID, token, &value, AskCredentials)
	if w.variablePrompt == nil || w.variablePrompt.Kind != PromptSensitiveOverride {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}
	if _, ok := c.Overrides[token.ID.String()]; ok {
		t.Fatal("stored without asking")
	}

	relaunched := s.model()
	relaunched.Restore()
	if got := relaunched.collections[0].Overrides; len(got) != 1 || got[user.ID.String()] != "mine" {
		t.Fatalf("overrides %v", got)
	}
}

func TestCreatingEnvironmentFromAnotherDoesNotCopySecrets(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	host, token := literal("host", "example.test"), secret("token")
	host.Description = "API host"
	source := createEnvironment(t, w, c, "Production", host, token)
	w.SetSecretValue(environmentScope(source), c.ID, token.ID, "private-value")
	w.UpdateEnvironment(c.ID, source, "Production", true)
	id, ok := w.CreateEnvironmentFrom(c.ID, source, "Staging")
	if !ok {
		t.Fatal("creation failed")
	}
	entry, ok := c.Snapshot.Environment(id)
	if !ok || entry.Document.Name != "Staging" || !entry.Document.ConfirmBeforeSending || len(entry.Document.Variables) != 2 {
		t.Fatalf("unexpected environment: %+v", entry.Document)
	}
	copyHost, copyToken := entry.Document.Variables[0], entry.Document.Variables[1]
	if copyHost.ID == host.ID || copyHost.Value != host.Value || copyHost.Description != host.Description || copyToken.ID == token.ID || !copyToken.Secret || copyToken.Value != "" || !w.secretState(account(copyToken.ID, false, c)).missing {
		t.Fatalf("unexpected copied bindings: %+v %+v", copyHost, copyToken)
	}
	if c.ActiveEnvironment == nil || *c.ActiveEnvironment != id {
		t.Fatal("new environment not selected")
	}
	count := len(c.Snapshot.Environments)
	if _, ok := w.CreateEnvironmentFrom(c.ID, model.NewID(), "Missing"); ok || len(c.Snapshot.Environments) != count {
		t.Fatal("missing source created an environment")
	}
}

func TestDuplicatingAnEnvironmentCopiesSecretValuesOnlyWhenAsked(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	token := secret("token")
	prod := createEnvironment(t, w, c, "Prod", token)
	w.SetSecretValue(environmentScope(prod), c.ID, token.ID, "prod-value")
	added := func(known ...model.ID) (model.ID, model.VariableBinding) {
		for _, environment := range c.Snapshot.Environments {
			if !slices.Contains(known, environment.ID()) {
				return environment.ID(), environment.Document.Variables[0]
			}
		}
		t.Fatal("no new environment")
		return model.ID{}, model.VariableBinding{}
	}

	w.DuplicateEnvironment(c.ID, prod, false)
	plain, plainToken := added(prod)
	if plainToken.ID == token.ID || !w.secretState(account(plainToken.ID, false, c)).missing {
		t.Fatalf("copied: %+v", plainToken)
	}
	w.DuplicateEnvironment(c.ID, prod, true)
	_, copied := added(prod, plain)
	if got := s.secrets.Values()[secrets.Account(c.ID, copied.ID)]; got != "prod-value" {
		t.Fatalf("value %q", got)
	}
}

func TestDeletingAnEnvironmentNamesTheRequestsThatNeedIt(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	local := createEnvironment(t, w, c, "Local", literal("host", "localhost:8080"))
	addRequest(t, w, c, "Uses host", "http://{{host}}/health")
	addRequest(t, w, c, "Fixed", "http://localhost/health")
	if got := w.RequestsAffectedByDeleting(c.ID, local); !slices.Equal(got, []string{"Uses host"}) {
		t.Fatalf("affected %v", got)
	}
}

func TestImportingANameThatAlreadyExistsNeedsAChoice(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	saveBindings(t, w, c, literal("host", "old"))
	rows, err := ParseVariables("host=new\nAPI_TOKEN=abc123def\n")
	if err != nil || len(rows) != 2 || rows[0].Secret || !rows[1].Secret {
		t.Fatalf("rows %+v %v", rows, err)
	}
	if w.ImportVariables(collectionScope, c.ID, rows) || len(w.bindings(collectionScope, c)) != 1 {
		t.Fatal("imported without a choice")
	}
	rows[0].Duplicate = ReplaceExisting
	if !w.ImportVariables(collectionScope, c.ID, rows) {
		t.Fatalf("prompt %+v", w.variablePrompt)
	}
	bindings := w.bindings(collectionScope, c)
	if len(bindings) != 2 || bindings[0].Name != "host" || bindings[0].Value != "new" || bindings[1].Name != "API_TOKEN" || !bindings[1].Secret {
		t.Fatalf("bindings %+v", bindings)
	}
	if s.secrets.Values()[secrets.Account(c.ID, bindings[1].ID)] != "abc123def" || strings.Contains(allText(t, c.Path), "abc123def") {
		t.Fatalf("stored %v", s.secrets.Values())
	}
}

func TestStoreAsSecretsKeepsTheCredentialOutOfTheFileAndStillSendsIt(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	e := scratch(w, server.URL+"/me")
	draft(w, e, func(d *model.RequestDocument) {
		d.Name = "Me"
		d.HTTP.Headers = []model.KeyValue{row("Authorization", "Bearer s3cr3t-value")}
	})
	if _, ok := w.Commit(e.Item, PendingSave{Document: e.Draft, Collection: c.ID}, CommitOptions{}); ok || e.SavePrompt.Kind != SaveSensitive {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}

	if _, ok := w.StoreCredentialsAsSecrets(e.Item, e.SavePrompt.Pending); !ok {
		t.Fatalf("prompt %+v %+v", e.SavePrompt, w.variablePrompt)
	}
	if !strings.Contains(read(t, s.requestFiles(c)[0]), "Bearer {{authorization}}") || strings.Contains(allText(t, c.Path), "s3cr3t-value") || e.hasUnsavedChanges() {
		t.Fatalf("file %s", read(t, s.requestFiles(c)[0]))
	}
	send(t, w, e.Item)
	if got := server.Requests()[0].Values("Authorization"); !slices.Equal(got, []string{"Bearer s3cr3t-value"}) {
		t.Fatalf("sent %v", got)
	}
	if strings.Contains(e.LastResult.Resolution.Redact("Bearer s3cr3t-value"), "s3cr3t-value") {
		t.Fatal("the secret is shown")
	}
}

func TestConfirmBeforeSendingAsksFirst(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	prod := createEnvironment(t, w, c, "Production")
	w.UpdateEnvironment(c.ID, prod, "Production", true)
	item := addRequest(t, w, c, "Health", server.URL+"/")
	e := w.editor(item)

	if w.Send(item, false) != nil || e.ConfirmingSendIn != "Production" || len(server.Requests()) != 0 {
		t.Fatalf("confirming %q", e.ConfirmingSendIn)
	}
	wait(t, w.Send(item, true))
	if len(server.Requests()) != 1 {
		t.Fatalf("requests %d", len(server.Requests()))
	}
}

func TestSavingTwoVariablesWithOneIDWritesNothing(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	manifest := filepath.Join(c.Path, "collection.json")
	user := literal("user", "ada")
	if w.SaveBindings(collectionScope, c.ID, []model.VariableBinding{user, user}, PlainTextAnyway) {
		t.Fatal("saved two variables with one id")
	}
	if strings.Contains(read(t, manifest), "ada") {
		t.Fatal("wrote the duplicates")
	}
}
