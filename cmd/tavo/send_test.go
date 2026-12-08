package main

import (
	"context"
	"fmt"
	"maps"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
	"github.com/gbvillarinho/tavo/internal/transport"
	"github.com/gbvillarinho/tavo/internal/variables"
)

func replies(reply testsupport.Reply) func(testsupport.Captured) testsupport.Reply {
	return func(testsupport.Captured) testsupport.Reply { return reply }
}

func sendArgs(root, request string, more ...string) []string {
	return append([]string{"send", "--collection", root, "--request", request}, more...)
}

func sameOnTheWire(t *testing.T, a, b testsupport.Captured) {
	t.Helper()
	if a.Method != b.Method || a.Target != b.Target || string(a.Body) != string(b.Body) || !maps.EqualFunc(a.Header, b.Header, slices.Equal) {
		t.Fatalf("different requests:\n%+v\n%+v", a, b)
	}
}

func TestSendsTheSavedRequestLikeTheAppDoes(t *testing.T) {
	server := testsupport.NewServer(t, replies(testsupport.Text(`{"ok":true}`, 201)))
	root, id := collection(t, t.TempDir(), model.HTTPRequest{
		Method: "POST", URL: server.URL + "/items",
		Query:   []model.KeyValue{row("q", "a b"), row("q", "c")},
		Headers: []model.KeyValue{row("Accept", "application/json"), row("X-Tag", "1")},
		Body:    model.Body{Type: model.BodyText, Text: `{"name":"x"}`, ContentType: "application/json"},
	})
	r := tavo(t, "", nil, sendArgs(root, id)...).expect(t, 0, "201 Created")
	if string(r.stdout) != `{"ok":true}` {
		t.Fatal(string(r.stdout))
	}

	// Parity: the in-process executor sends the same thing for the same saved request.
	snapshot, _, err := storage.ReadSnapshot(root)
	if err != nil {
		t.Fatal(err)
	}
	saved, _ := snapshot.Request(model.MustParseID(id))
	transport.NewExecutor().Execute(context.Background(), saved.Document.HTTP)
	sameOnTheWire(t, server.Requests()[0], server.Requests()[1])
}

func TestErrorStatusStillSucceeds(t *testing.T) {
	server := testsupport.NewServer(t, replies(testsupport.Text("boom", 500)))
	root, id := collection(t, t.TempDir(), model.HTTPRequest{URL: server.URL + "/"})
	if r := tavo(t, "", nil, sendArgs(root, id)...).expect(t, 0); string(r.stdout) != "boom" {
		t.Fatal(string(r.stdout))
	}
}

func TestTransportFailureExitsWithOne(t *testing.T) {
	root, id := collection(t, t.TempDir(), model.HTTPRequest{URL: fmt.Sprintf("http://127.0.0.1:%d/", testsupport.UnusedPort(t))})
	if r := tavo(t, "", nil, sendArgs(root, id)...).expect(t, 1, "Connection failed"); len(r.stdout) != 0 {
		t.Fatal(string(r.stdout))
	}
}

func TestTruncatedBodyExitsWithOne(t *testing.T) {
	server := testsupport.NewServer(t, replies(testsupport.Reply{Status: 200, Body: []byte(strings.Repeat("a", 32<<20+1))}))
	root, id := collection(t, t.TempDir(), model.HTTPRequest{URL: server.URL + "/huge"})
	if r := tavo(t, "", nil, sendArgs(root, id)...).expect(t, 1, "only the beginning"); len(r.stdout) != 32<<20 {
		t.Fatal(len(r.stdout))
	}
}

func TestUnknownRequestExitsWithTwo(t *testing.T) {
	root, _ := collection(t, t.TempDir(), model.HTTPRequest{URL: "http://127.0.0.1/"})
	tavo(t, "", nil, sendArgs(root, model.NewID().String())...).expect(t, 2)
	tavo(t, "", nil, sendArgs(root, "not-an-id")...).expect(t, 2)
}

func TestUnreadableCollectionExitsWithThree(t *testing.T) {
	tavo(t, "", nil, sendArgs(t.TempDir(), model.NewID().String())...).expect(t, 3, "not a Tavo collection")
}

func binding(name, value string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true}
}

// The CLI resolves with the same inputs as the app: environment, collection variables, this computer's
// globals and overrides, and --var above them all.
func TestVariablesResolveLikeTheAppDoes(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	dir := t.TempDir()
	store := newStore(t, filepath.Join(dir, "api"))
	manifest := store.Snapshot().Manifest
	shared := binding("region", "eu")
	manifest.Variables = []model.VariableBinding{binding("base", "http://unused.invalid"), shared}
	if _, err := store.SaveManifest(manifest, storage.SaveOptions{}); err != nil {
		t.Fatal(err)
	}
	environment, err := store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: "Local", Variables: []model.VariableBinding{binding("base", server.URL)}}, storage.SaveOptions{})
	if err != nil {
		t.Fatal(err)
	}
	request := model.HTTPRequest{URL: "{{base}}/{{region}}/{{version}}", Headers: []model.KeyValue{row("X-User", "{{user}}")}}
	id := save(t, store, request)

	support := filepath.Join(dir, "support")
	root := store.Root()
	local := storage.LocalState{
		Collections: []storage.LocalCollection{{ID: model.NewID(), ManifestID: &manifest.ID, Path: root, Overrides: map[string]string{shared.ID.String(): "us"}, InSidebar: true}},
		Globals:     []model.VariableBinding{binding("user", "ada"), binding("version", "v1")},
	}
	if err := storage.WriteLocalFile(support, storage.StateFileName, local.Object()); err != nil {
		t.Fatal(err)
	}
	tavo(t, support, nil, sendArgs(root, id.String(), "--env", "Local", "--var", "version=v2")...).expect(t, 0)

	snapshot := store.Snapshot()
	environmentID := environment.ID()
	app := variables.Assemble(&snapshot, &environmentID, local.Collections[0].OverrideValues(), local.Globals,
		[]variables.Definition{{Name: "version", Value: "v2", Enabled: true, Source: variables.Source{Kind: variables.SourceTemporary}}}, nil)
	saved, _ := snapshot.Request(id)
	transport.NewExecutor().Execute(context.Background(), app.ResolveRequest(saved.Document.HTTP, nil).Request)

	fromCLI, fromApp := server.Requests()[0], server.Requests()[1]
	if fromCLI.Target != "/us/v2" || !reflect.DeepEqual(fromCLI.Values("X-User"), []string{"ada"}) {
		t.Fatal(fromCLI.Target, fromCLI.Values("X-User"))
	}
	sameOnTheWire(t, fromCLI, fromApp)
}

func TestAnUnresolvedVariableExitsWithTwoAndSendsNothing(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	root, id := collection(t, t.TempDir(), model.HTTPRequest{URL: server.URL + "/{{missing_thing}}"})
	tavo(t, "", nil, sendArgs(root, id)...).expect(t, 2, "missing_thing")
	if len(server.Requests()) != 0 {
		t.Fatal("something was sent")
	}
}

func TestEnvironmentSelectionErrorsExitWithTwo(t *testing.T) {
	dir := t.TempDir()
	store := newStore(t, filepath.Join(dir, "api"))
	id := save(t, store, model.HTTPRequest{URL: "http://127.0.0.1/"}).String()
	for range 2 {
		if _, err := store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: "Twin"}, storage.SaveOptions{}); err != nil {
			t.Fatal(err)
		}
	}
	tavo(t, "", nil, sendArgs(store.Root(), id, "--env", "Nope")...).expect(t, 2, "Twin")
	tavo(t, "", nil, sendArgs(store.Root(), id, "--env", "Twin")...).expect(t, 2, "id instead")
}

func TestSecretsFromTheEnvironmentAreSentButNeverPrinted(t *testing.T) {
	secret := "cli-s3cr3t-" + model.NewID().String()
	env := []string{"TAVO_TEST_TOKEN=" + secret}
	server := testsupport.NewServer(t, nil)
	dir := t.TempDir()
	root, id := collection(t, dir, model.HTTPRequest{URL: server.URL + "/", Headers: []model.KeyValue{row("Authorization", "Bearer {{token}}")}})
	sent := tavo(t, "", env, sendArgs(root, id, "--secret-from-env", "token=TAVO_TEST_TOKEN")...).expect(t, 0)
	if got := server.Requests()[0].Values("Authorization"); !slices.Equal(got, []string{"Bearer " + secret}) {
		t.Fatal(got)
	}
	if strings.Contains(sent.stderr, secret) {
		t.Fatal("the secret was printed")
	}

	// A warning that quotes the header value it sent (cookie lines are joined) shows it masked.
	repeatedRoot, repeatedID := collection(t, t.TempDir(), model.HTTPRequest{URL: server.URL + "/", Headers: []model.KeyValue{
		row("Cookie", "{{token}}"), row("Cookie", "{{token}}"),
	}})
	warned := tavo(t, "", env, sendArgs(repeatedRoot, repeatedID, "--secret-from-env", "token=TAVO_TEST_TOKEN")...).expect(t, 0, "Cookie", variables.Mask)
	if got := server.Requests()[1].Values("Cookie"); !slices.Equal(got, []string{secret + "; " + secret}) {
		t.Fatal(got)
	}
	if strings.Contains(warned.stderr, secret) {
		t.Fatal("the secret was printed")
	}

	tavo(t, "", env, sendArgs(root, id, "--secret-from-env", "token=TAVO_TEST_UNSET_VARIABLE")...).expect(t, 2)
}

// ArgumentParser's behaviors that scripts may rely on.
func TestHelpVersionAndUsageErrors(t *testing.T) {
	if r := tavo(t, "", nil, "--version").expect(t, 0); strings.TrimSpace(string(r.stdout)) != model.Version {
		t.Fatal(string(r.stdout))
	}
	for _, args := range [][]string{{}, {"--help"}, {"help", "send"}, {"send", "--help"}} {
		if r := tavo(t, "", nil, args...).expect(t, 0); !strings.Contains(string(r.stdout), "Usage") {
			t.Fatal(args, string(r.stdout))
		}
	}
	tavo(t, "", nil, "send").expect(t, 2, "required")
	tavo(t, "", nil, "send", "--nope").expect(t, 2)
	tavo(t, "", nil, "frobnicate").expect(t, 2)
}
