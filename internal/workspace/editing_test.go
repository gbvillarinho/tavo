package workspace

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// Editing a {{name}} from its popover, beside the request: the new value goes where the value that is sent
// comes from, and the next send uses it.

func TestTheValueIsWrittenToTheSelectedEnvironmentThatSuppliesIt(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	saveBindings(t, w, c, literal("stage", "shared"))
	qa := createEnvironment(t, w, c, "QA", literal("stage", "qa"))
	prod := createEnvironment(t, w, c, "Prod", literal("stage", "prod"))
	w.SelectEnvironment(c.ID, &qa)
	item := addRequest(t, w, c, "Health", server.URL+"/{{stage}}")

	source := w.ReferenceDetails(item, "stage").Editable
	if source == nil || source.Value != "qa" || !w.SetValue(item, *source, "qa-2") {
		t.Fatalf("source %+v", source)
	}
	// The value it shadows and the other environment are untouched.
	for scope, want := range map[Scope]string{environmentScope(qa): "qa-2", collectionScope: "shared", environmentScope(prod): "prod"} {
		if got := values(w.bindings(scope, c)); !slices.Equal(got, []string{want}) {
			t.Errorf("%v: %v, want %s", scope, got, want)
		}
	}
	send(t, w, item)
	if !slices.Equal(targets(server), []string{"/qa-2"}) {
		t.Fatalf("targets %v", targets(server))
	}
}

func TestThisMacsValueIsEditedInsteadOfTheSharedOne(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	host := literal("host", "api.example.com")
	saveBindings(t, w, c, host)
	local := "localhost:8080"
	w.SetOverride(c.ID, host, &local, AskCredentials)
	item := addRequest(t, w, c, "Health", "http://{{host}}/health")

	source := w.ReferenceDetails(item, "host").Editable
	if source == nil || !source.LocalOverride || source.Value != "localhost:8080" || !w.SetValue(item, *source, "localhost:9090") {
		t.Fatalf("source %+v", source)
	}
	if c.Overrides[host.ID.String()] != "localhost:9090" || !slices.Equal(values(w.bindings(collectionScope, c)), []string{"api.example.com"}) {
		t.Fatalf("overrides %v", c.Overrides)
	}
}

func TestSecretsAndUndefinedNamesAreNotEditedInPlace(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	saveBindings(t, w, c, secret("token"))
	item := addRequest(t, w, c, "Me", "http://localhost/{{token}}/{{missing}}")
	if w.ReferenceDetails(item, "token").Editable != nil || w.ReferenceDetails(item, "missing").Editable != nil {
		t.Fatal("editable")
	}
}

func TestCreatesAndOpensDistinctRequestsInTheChosenLocation(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	session := openWindow(w)
	first, ok := w.CreateRequest(session.ID, c.ID, nil)
	if !ok || !session.selects(first) || w.editor(first).Item.Scratch() {
		t.Fatalf("first %v %q", first, w.alert)
	}
	folder, ok := w.CreateFolder(c.ID, "Users", nil)
	if !ok {
		t.Fatal(w.alert)
	}
	second, ok := w.CreateRequest(session.ID, c.ID, &folder)
	if !ok || first == second || !session.selects(second) {
		t.Fatalf("second %v %q", second, w.alert)
	}
	entry, ok := c.Snapshot.Request(second.Request)
	if !ok || entry.Parent == nil || *entry.Parent != folder || len(c.Snapshot.Requests) != 2 {
		t.Fatalf("entry %+v", entry)
	}
	reopened, err := storage.Open(c.Path, storage.Options{})
	if err != nil || len(reopened.Snapshot().Requests) != 2 {
		t.Fatalf("reopened %v", err)
	}
}

func TestMissingFolderDoesNotCreateOrOpenARequest(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	session := openWindow(w)
	before := *session.Selection
	missing := model.NewID()
	if _, ok := w.CreateRequest(session.ID, c.ID, &missing); ok || len(c.Snapshot.Requests) != 0 || !session.selects(before) || w.alert == "" {
		t.Fatalf("alert %q", w.alert)
	}
}

func TestNameValidationPreventsTraversalAndInvalidNames(t *testing.T) {
	for _, name := range []string{"", "  ", ".", "..", "a/b", "a:b", "name\nnext"} {
		if CollectionNameError(name) == "" {
			t.Errorf("%q was accepted", name)
		}
	}
	for _, name := range []string{"My API", "Backend v2", "produção", "  My API  "} {
		if message := CollectionNameError(name); message != "" {
			t.Errorf("%q: %s", name, message)
		}
	}
}

func TestDefaultParentIsCreatedWithoutChangingExistingContents(t *testing.T) {
	documents := t.TempDir()
	parent, err := PrepareDefaultLocation(documents)
	if err != nil || parent != filepath.Join(documents, "Tavo", "Collections") {
		t.Fatal(parent, err)
	}
	existing := filepath.Join(parent, "existing.txt")
	write(t, existing, "keep")
	if _, err := PrepareDefaultLocation(documents); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(existing); err != nil || string(data) != "keep" {
		t.Fatal(string(data), err)
	}
}

// The variables manager marks the rows the open request reads: the definition whose value is sent,
// definitions that are not sent and why, and references that nothing defines.

func TestMarksTheSentDefinitionAndExplainsTheOthers(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "Library")
	prodHost, qaHost := literal("HOST", "https://api.library.test"), literal("HOST", "https://api.qa.library.test")
	debug := literal("DEBUG", "true")
	debug.Enabled = false
	collectionHost, unused := literal("HOST", "https://fallback.test"), literal("UNUSED", "x")
	createEnvironment(t, w, c, "prod", prodHost)
	qa := createEnvironment(t, w, c, "qa", qaHost, debug)
	saveBindings(t, w, c, collectionHost, unused)
	w.SelectEnvironment(c.ID, &qa)
	item := addRequest(t, w, c, "Books", "{{HOST}}/books?debug={{DEBUG}}&token={{TOKEN}}")

	usage := w.Usage(item)
	if sent := usage.Marker(qaHost); sent == nil || !sent.InEffect || sent.IsProblem || !strings.Contains(sent.Help, "https://api.qa.library.test") {
		t.Errorf("sent %+v", sent)
	}
	if shadowed := usage.Marker(collectionHost); shadowed == nil || shadowed.InEffect || !strings.Contains(shadowed.Help, "Environment “qa”") {
		t.Errorf("shadowed %+v", shadowed)
	}
	if other := usage.Marker(prodHost); other == nil || other.InEffect {
		t.Errorf("other environment %+v", other)
	}
	if disabled := usage.Marker(debug); disabled == nil || disabled.InEffect || !disabled.IsProblem || !strings.Contains(disabled.Help, "disabled") {
		t.Errorf("disabled %+v", disabled)
	}
	if usage.Marker(unused) != nil || !slices.Equal(usage.Undefined, []string{"TOKEN"}) {
		t.Errorf("unused %+v, undefined %v", usage.Marker(unused), usage.Undefined)
	}
}

func TestANameOnlyAnUnselectedEnvironmentDefinesIsListedAndMarked(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "Library")
	prodHost := literal("HOST", "https://api.library.test")
	createEnvironment(t, w, c, "prod", prodHost)
	w.SelectEnvironment(c.ID, nil)
	usage := w.Usage(addRequest(t, w, c, "Books", "{{HOST}}/books"))

	// Nothing the request can see defines HOST, so it can be created from the manager, and the definition in
	// the unselected environment says when it would be used.
	if !slices.Equal(usage.Undefined, []string{"HOST"}) {
		t.Fatalf("undefined %v", usage.Undefined)
	}
	if marker := usage.Marker(prodHost); marker == nil || marker.InEffect || !strings.Contains(marker.Help, "when this environment is selected") {
		t.Fatalf("marker %+v", marker)
	}
}

func TestSwitchingTheEnvironmentMovesTheMark(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "Library")
	prodHost, qaHost := literal("HOST", "https://api.library.test"), literal("HOST", "https://api.qa.library.test")
	prod := createEnvironment(t, w, c, "prod", prodHost)
	qa := createEnvironment(t, w, c, "qa", qaHost)
	item := addRequest(t, w, c, "Books", "{{HOST}}/books")

	expect := func(environment model.ID, sent, other model.VariableBinding) {
		t.Helper()
		w.SelectEnvironment(c.ID, &environment)
		usage := w.Usage(item)
		if a, b := usage.Marker(sent), usage.Marker(other); a == nil || !a.InEffect || b == nil || b.InEffect {
			t.Fatalf("markers %+v %+v", a, b)
		}
	}
	expect(qa, qaHost, prodHost)
	expect(prod, prodHost, qaHost)
}

// The URL field and the Params table edit the same request: text typed in the field becomes rows, and the
// field shows rows in a form that sends the same request.

func TestTypedTextBecomesRows(t *testing.T) {
	for _, test := range []struct {
		typed, url string
		rows       [][2]string
	}{
		{"http://h/p?a=1&a=2&b=", "http://h/p", [][2]string{{"a", "1"}, {"a", "2"}, {"b", ""}}},
		{"http://h/p?q=a%20b&r=ü", "http://h/p", [][2]string{{"q", "a%20b"}, {"r", "ü"}}},
		{"http://h/p?flag", "http://h/p", [][2]string{{"flag", ""}}},
		{"http://h/p?a=b=c", "http://h/p", [][2]string{{"a", "b=c"}}},
		{"http://h/p?a=1#section", "http://h/p#section", [][2]string{{"a", "1"}}},
		{"http://h/p?", "http://h/p", nil},
		{"http://h/p?&a=1&&", "http://h/p", [][2]string{{"a", "1"}}},
	} {
		r := model.NewHTTPRequest()
		setDisplayURL(&r, test.typed)
		var rows [][2]string
		for _, q := range r.Query {
			rows = append(rows, [2]string{q.Name, q.Value})
		}
		if r.URL != test.url || !slices.Equal(rows, test.rows) {
			t.Errorf("%q: %q %v", test.typed, r.URL, rows)
		}
		// The field keeps the text exactly as typed.
		if !URLShownBy(r, test.typed) {
			t.Errorf("%q is not recognized as shown", test.typed)
		}
	}
}

func TestDisabledAndBlankRowsSurviveEditingTheURL(t *testing.T) {
	r := model.NewHTTPRequest()
	debug := model.KeyValue{Name: "debug", Value: "1"}
	r.Query = []model.KeyValue{debug, row("a", "1"), row("", "")}
	setDisplayURL(&r, "http://h/p?a=2&b=3")
	if want := []model.KeyValue{debug, row("a", "2"), row("", ""), row("b", "3")}; !slices.Equal(r.Query, want) {
		t.Fatalf("rows %+v", r.Query)
	}
	if got := DisplayURL(r); got != "http://h/p?a=2&b=3" {
		t.Fatalf("shown %q", got)
	}
}

func TestAStoredURLThatAlreadyHasAQueryKeepsItsRows(t *testing.T) {
	r := model.NewHTTPRequest()
	r.URL, r.Query = "http://h/p?x=1", []model.KeyValue{row("a", "2")}
	if got := DisplayURL(r); got != "http://h/p?x=1&a=2" {
		t.Fatalf("shown %q", got)
	}
}

func TestRowsFromTheTableAreShownAsTheySend(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/search")
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Query = []model.KeyValue{row("q", "R&D #1"), row("a=b", "c")} })
	if got := DisplayURL(e.Draft.HTTP); got != server.URL+"/search?q=R%26D %231&a%3Db=c" {
		t.Fatalf("shown %q", got)
	}
	send(t, w, e.Item)
	// As if the user retyped the URL field as shown.
	w.SetDisplayURL(e.Item, DisplayURL(e.Draft.HTTP))
	send(t, w, e.Item)
	want := "/search?q=R%26D%20%231&a%3Db=c"
	if !slices.Equal(targets(server), []string{want, want}) {
		t.Fatalf("targets %v", targets(server))
	}
}

// The response's Headers tab: credentials are hidden until the user reveals them.

func TestCredentialsAreMasked(t *testing.T) {
	for _, h := range []Header{
		// Request headers sent.
		header("Authorization", "Bearer s3cr3t"), header("Proxy-Authorization", "Basic dXNlcjpwYXNz"), header("Cookie", "session=abc123"), header("X-API-Key", "k-123"),
		// Response headers.
		header("Set-Cookie", "session=abc123; HttpOnly"), header("x-auth-token", "t-456"),
	} {
		if strings.Contains(h.Display(false), h.Value) || h.Display(true) != h.Value {
			t.Errorf("%s: %q", h.Name, h.Display(false))
		}
	}
}

func TestOrdinaryHeadersAreShownAsReceived(t *testing.T) {
	if got := header("Content-Type", "application/json").Display(false); got != "application/json" {
		t.Fatalf("shown %q", got)
	}
}

func TestPreviewLimitsAndNonJSONAreNotHighlighted(t *testing.T) {
	if plain := PreviewBody([]byte("plain text"), true); plain.Text != "plain text" || plain.JSON {
		t.Errorf("plain %+v", plain)
	}
	if invalid := PreviewBody([]byte{0xff}, true); invalid.Text != "" || invalid.Note == "" {
		t.Errorf("invalid %+v", invalid)
	}
	if large := PreviewBody([]byte(strings.Repeat(" ", PreviewLimit+1)), true); large.JSON || large.Note == "" {
		t.Errorf("large note %q", large.Note)
	}
}
