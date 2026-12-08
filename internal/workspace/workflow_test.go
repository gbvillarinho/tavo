package workspace

import (
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/testsupport"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// The first-launch journey and the rules around it, driven through the model the views use. "Relaunch" is
// a second workspace reading the same support directory, as a new process would.

func TestComposeSendSaveRelaunchAndReopen(t *testing.T) {
	s := newSandbox(t)
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		return testsupport.Reply{Status: 200, Headers: [][2]string{{"Content-Type", "application/json"}}, Body: []byte(`{"users":[]}`)}
	})
	w := s.model()
	e := scratch(w, server.URL+"/users?page=2&tag=a&tag=b")
	draft(w, e, func(d *model.RequestDocument) {
		d.Name = "Create user"
		d.HTTP.Method = "POST"
		d.HTTP.Headers = []model.KeyValue{row("Accept", "application/json"), {Name: "X-Debug", Value: "1"}}
		d.HTTP.Body = model.Body{Type: model.BodyText, Text: `{"name":"Ada"}`, ContentType: "application/json"}
	})

	send(t, w, e.Item)
	response := e.LastResult.Execution.Response
	if response == nil || response.StatusCode != 200 || string(response.Body) != `{"users":[]}` {
		t.Fatalf("response %+v", e.LastResult.Execution)
	}
	sent := server.Requests()[0]
	if sent.Method != "POST" || sent.Target != "/users?page=2&tag=a&tag=b" || len(sent.Values("X-Debug")) != 0 || string(sent.Body) != `{"name":"Ada"}` {
		t.Fatalf("sent %+v", sent)
	}

	c := s.collection(w, "Users API")
	item, ok := w.Commit(e.Item, PendingSave{Document: e.Draft, Collection: c.ID}, CommitOptions{})
	if !ok || item != (Item{Collection: c.ID, Request: e.Draft.ID}) {
		t.Fatalf("item %v, prompt %+v", item, e.SavePrompt)
	}
	if e.Item.Scratch() || e.hasUnsavedChanges() || len(w.scratch) != 0 {
		t.Fatalf("the editor is still unsaved: %+v", e)
	}
	if files := s.requestFiles(c); len(files) != 1 || filepath.Base(files[0]) != "create-user.request.json" {
		t.Fatalf("files %v", files)
	}

	relaunched := s.model()
	relaunched.Restore()
	reopened := relaunched.collections[0]
	if reopened.Name() != "Users API" {
		t.Fatalf("name %q", reopened.Name())
	}
	entry := reopened.Snapshot.Requests[0]
	again := relaunched.editor(Item{Collection: reopened.ID, Request: entry.Document.ID})
	if !same(again.Draft, e.Draft) || again.hasUnsavedChanges() {
		t.Fatalf("reopened %+v, want %+v", again.Draft, e.Draft)
	}
	send(t, relaunched, again.Item)
	all := server.Requests()
	if len(all) != 2 || !reflect.DeepEqual(all[1].Header, sent.Header) || all[1].Target != sent.Target || string(all[1].Body) != string(sent.Body) {
		t.Fatalf("second request differs: %+v", all)
	}
}

func TestAFailedSendKeepsThePreviousResponseSeparate(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/")
	send(t, w, e.Item)
	first := e.LastResult.Execution
	if first.Response == nil || first.Response.StatusCode != 200 {
		t.Fatalf("first %+v", first)
	}
	w.SetDisplayURL(e.Item, "http://127.0.0.1:"+unusedPort(t)+"/")
	send(t, w, e.Item)
	last := e.LastResult.Execution
	if last.Failure == nil || last.Failure.Category != transport.Connection || last.ID == first.ID || e.LastResponse.Execution.ID != first.ID {
		t.Fatalf("last %+v, response %+v", last, e.LastResponse.Execution)
	}
}

func TestEditingAfterASendMarksTheResultStale(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/")
	send(t, w, e.Item)
	if e.resultIsStale() {
		t.Fatal("stale right after sending")
	}
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Headers = append(d.HTTP.Headers, row("X-New", "1")) })
	if !e.resultIsStale() {
		t.Fatal("not stale after an edit")
	}
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Headers = d.HTTP.Headers[:len(d.HTTP.Headers)-1] })
	if e.resultIsStale() {
		t.Fatal("stale after undoing the edit")
	}
}

func TestCancelStopsTheRequestInFlight(t *testing.T) {
	server, arrivals := withheldServer(t)
	w := newSandbox(t).model()
	e := scratch(w, server.URL+"/slow")
	done := w.Send(e.Item, false)
	<-arrivals
	if !w.running(e) {
		t.Fatal("not running")
	}
	w.Cancel(e.Item)
	wait(t, done)
	if e.LastResult.Execution.Failure.Category != transport.Canceled || e.Running {
		t.Fatalf("result %+v", e.LastResult.Execution)
	}
}

func (w *Workspace) running(e *Editor) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return e.Running
}

func TestCredentialsStayOutOfTheFileUnlessIncluded(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	e := scratch(w, "https://api.example.test/me?access_token=abc123")
	draft(w, e, func(d *model.RequestDocument) {
		d.Name = "Me"
		d.HTTP.Headers = []model.KeyValue{row("Authorization", "Bearer s3cr3t")}
	})
	pending := PendingSave{Document: e.Draft, Collection: c.ID}

	if _, ok := w.Commit(e.Item, pending, CommitOptions{}); ok {
		t.Fatal("saved without asking")
	}
	if e.SavePrompt.Kind != SaveSensitive || !slices.Equal(e.SavePrompt.Names, []string{"Authorization (header)", "access_token (query parameter)"}) {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if len(s.requestFiles(c)) != 0 {
		t.Fatal("a file was written")
	}

	if _, ok := w.Commit(e.Item, pending, CommitOptions{Sensitive: RemoveSensitive}); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	text := read(t, s.requestFiles(c)[0])
	if strings.Contains(text, "s3cr3t") || strings.Contains(text, "abc123") || !strings.Contains(text, "Authorization") {
		t.Fatalf("file %s", text)
	}
	// The editor keeps the values and shows that they are not in the file.
	if e.Draft.HTTP.Headers[0].Value != "Bearer s3cr3t" || !e.hasUnsavedChanges() {
		t.Fatalf("draft %+v", e.Draft)
	}
}

func TestARenameMadeWhileTheSaveIsPendingIsKept(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	e := scratch(w, "")
	rename := func(name string) { draft(w, e, func(d *model.RequestDocument) { d.Name = name }) }
	draft(w, e, func(d *model.RequestDocument) {
		d.Name = "Me"
		d.HTTP.Headers = []model.KeyValue{row("Authorization", "Bearer s3cr3t")}
	})
	include := CommitOptions{Sensitive: IncludeSensitive}
	if _, ok := w.Commit(e.Item, PendingSave{Document: e.Draft, Collection: c.ID}, include); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}

	// Submitted as "Me v2"; while the credentials prompt is open the user renames it again.
	rename("Me v2")
	w.Save(e.Item)
	if e.SavePrompt == nil || e.SavePrompt.Kind != SaveSensitive {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	pending := e.SavePrompt.Pending
	rename("Me v3")
	if _, ok := w.Commit(e.Item, pending, include); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if e.Draft.Name != "Me v3" || !e.hasUnsavedChanges() || !strings.Contains(read(t, s.requestFiles(c)[0]), `"name" : "Me v2"`) {
		t.Fatalf("draft %+v", e.Draft)
	}

	// Without an intervening edit the saved name is adopted and nothing is left unsaved.
	w.Save(e.Item)
	if _, ok := w.Commit(e.Item, e.SavePrompt.Pending, include); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if e.Draft.Name != "Me v3" || e.hasUnsavedChanges() {
		t.Fatalf("draft %+v", e.Draft)
	}
}

func TestRemovingACollectionCancelsItsRunningRequests(t *testing.T) {
	server, arrivals := withheldServer(t)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	e := scratch(w, server.URL+"/slow")
	draft(w, e, func(d *model.RequestDocument) { d.Name = "Slow" })
	item, ok := w.Commit(e.Item, PendingSave{Document: e.Draft, Collection: c.ID}, CommitOptions{})
	if !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	done := w.Send(item, false)
	<-arrivals
	w.RemoveCollection(c.ID)
	wait(t, done)

	if e.LastResult.Execution.Failure.Category != transport.Canceled || e.Running || w.editors[item] != nil {
		t.Fatalf("editor %+v", e)
	}
}

func TestAFileChangedOutsideTavoIsNeverOverwritten(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	e := scratch(w, "http://localhost:8080/health")
	draft(w, e, func(d *model.RequestDocument) { d.Name = "Health" })
	if _, ok := w.Commit(e.Item, PendingSave{Document: e.Draft, Collection: c.ID}, CommitOptions{}); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	file, original := s.requestFiles(c)[0], e.Draft.ID

	external := `{ "edited": "in another editor" }`
	write(t, file, external)
	draft(w, e, func(d *model.RequestDocument) { d.Name = "Health check" })
	w.Save(e.Item)
	if e.SavePrompt == nil || e.SavePrompt.Kind != SaveConflict || read(t, file) != external {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}

	copied, ok := w.SaveAsCopy(e.Item, e.SavePrompt.Pending)
	if !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if read(t, file) != external || e.Item != copied || e.Draft.ID == original || e.Draft.Name != "Health check copy" || e.hasUnsavedChanges() || len(s.requestFiles(c)) != 2 {
		t.Fatalf("editor %+v, files %v", e, s.requestFiles(c))
	}
}

func TestRelaunchFollowsAMovedCollectionAndReportsADeletedOne(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	s.collection(w, "Moved")
	s.collection(w, "Deleted")
	if err := os.Rename(s.path("Moved"), s.path("Renamed")); err != nil {
		t.Fatal(err)
	}
	if err := os.RemoveAll(s.path("Deleted")); err != nil {
		t.Fatal(err)
	}

	relaunched := s.model()
	relaunched.Restore()
	if len(relaunched.collections) != 2 {
		t.Fatalf("collections %d", len(relaunched.collections))
	}
	moved, deleted := relaunched.collections[0], relaunched.collections[1]
	if moved.Path != s.path("Renamed") || moved.Snapshot == nil || moved.Snapshot.Manifest.Name != "Moved" {
		t.Fatalf("moved %+v", moved)
	}
	if deleted.Snapshot != nil || deleted.Problem == "" || filepath.Base(deleted.Path) != "Deleted" {
		t.Fatalf("deleted %+v", deleted)
	}
	// Opening the moved folder again finds the existing entry instead of adding a second one.
	if id, ok := relaunched.AddCollection(s.path("Renamed"), ""); !ok || id != moved.ID || len(relaunched.collections) != 2 {
		t.Fatalf("added %v %v", id, ok)
	}
}
