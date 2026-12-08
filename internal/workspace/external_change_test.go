package workspace

import (
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/transport"
)

// Collection files changed by other programs (an editor, Git, a file manager), and changes made from the
// sidebar.

func replaceIn(t *testing.T, path, old, new string) {
	t.Helper()
	text := read(t, path)
	if !strings.Contains(text, old) {
		t.Fatalf("%q not in %s", old, text)
	}
	write(t, path, strings.ReplaceAll(text, old, new))
}

func TestACleanEditorTakesTheChangeAndAnEditedOneShowsTheConflict(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	clean := w.editor(addRequest(t, w, c, "Clean", "http://localhost.test/clean"))
	edited := w.editor(addRequest(t, w, c, "Edited", "http://localhost.test/edited"))
	draft(w, edited, func(d *model.RequestDocument) { d.HTTP.Method = "PUT" })
	for _, e := range []*Editor{clean, edited} {
		replaceIn(t, fileOf(t, c, e.Item), "localhost.test", "example.test")
	}
	editedFile := read(t, fileOf(t, c, edited.Item))

	w.Refresh(c.ID)
	if clean.Draft.HTTP.URL != "http://example.test/clean" || clean.hasUnsavedChanges() || clean.File.Kind != FileCurrent {
		t.Fatalf("clean %+v", clean)
	}
	if edited.File.Kind != FileChanged || edited.Draft.HTTP.URL != "http://localhost.test/edited" || edited.Draft.HTTP.Method != "PUT" {
		t.Fatalf("edited %+v", edited)
	}

	// Keep Mine, then Save: still refused, because the file is not the version the draft is based on.
	w.KeepMine(edited.Item)
	w.Save(edited.Item)
	if edited.SavePrompt == nil || edited.SavePrompt.Kind != SaveConflict || read(t, fileOf(t, c, edited.Item)) != editedFile {
		t.Fatalf("prompt %+v", edited.SavePrompt)
	}

	w.ReloadFromDisk(edited.Item)
	if edited.Draft.HTTP.URL != "http://example.test/edited" || edited.Draft.HTTP.Method != "GET" || edited.File.Kind != FileCurrent || edited.hasUnsavedChanges() {
		t.Fatalf("reloaded %+v", edited)
	}
}

func TestADeletedFileKeepsTheTabAndItsDraft(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	item := addRequest(t, w, c, "Health", "http://localhost/health")
	folder, ok := w.CreateFolder(c.ID, "Status", nil)
	if !ok {
		t.Fatal(w.alert)
	}
	w.Move(c.ID, item.Request, &folder, 0)
	session := openWindow(w)
	w.Open(session.ID, item, false)
	e := w.editor(item)
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Method = "PUT" })
	if err := os.Remove(fileOf(t, c, item)); err != nil {
		t.Fatal(err)
	}

	w.Refresh(c.ID)
	if e.File.Kind != FileDeleted || session.tab(item) < 0 || e.Draft.HTTP.Method != "PUT" {
		t.Fatalf("editor %+v", e)
	}
	w.Save(item)
	entry, ok := c.Snapshot.Request(item.Request)
	if e.File.Kind != FileCurrent || !ok || entry.Parent == nil || *entry.Parent != folder || !strings.Contains(read(t, fileOf(t, c, item)), `"method" : "PUT"`) {
		t.Fatalf("editor %+v, prompt %+v", e, e.SavePrompt)
	}
}

func TestRenamingFromTheSidebarKeepsTheDraft(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	item := addRequest(t, w, c, "Health", "http://localhost/health")
	e := w.editor(item)
	draft(w, e, func(d *model.RequestDocument) { d.HTTP.Method = "PUT" })

	w.RenameRequest(c.ID, item.Request, "Status")
	if e.Draft.Name != "Status" || e.Draft.HTTP.Method != "PUT" || e.Saved.HTTP.Method != "GET" || e.File.Kind != FileCurrent {
		t.Fatalf("editor %+v, alert %q", e, w.alert)
	}
	if !strings.Contains(read(t, fileOf(t, c, item)), `"name" : "Status"`) {
		t.Fatal("not renamed on disk")
	}
	w.Save(item)
	if e.SavePrompt != nil || e.hasUnsavedChanges() {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
}

func TestDeletingAFolderClosesItsTabsAndCancelsItsRequests(t *testing.T) {
	server, arrivals := withheldServer(t)
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	folder, ok := w.CreateFolder(c.ID, "Users", nil)
	if !ok {
		t.Fatal(w.alert)
	}
	item := addRequest(t, w, c, "Slow", server.URL+"/slow")
	session := openWindow(w)
	w.Open(session.ID, item, false)
	e := w.editor(item)

	// Moving keeps the tab: ids don't change.
	w.Move(c.ID, item.Request, &folder, 0)
	if entry, ok := c.Snapshot.Request(item.Request); !ok || entry.Parent == nil || *entry.Parent != folder || session.tab(item) < 0 {
		t.Fatalf("moved %+v", entry)
	}

	done := w.Send(item, false)
	<-arrivals
	if !w.Delete(c.ID, folder) {
		t.Fatal(w.alert)
	}
	wait(t, done)
	if e.LastResult.Execution.Failure.Category != transport.Canceled || slices.Contains(tabItems(session), item) || w.editors[item] != nil {
		t.Fatalf("editor %+v", e)
	}
}
