package workspace

import (
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// Tabs, and what a relaunch brings back. "Relaunch" is a second model reading the same support directory
// and credential store.

func openWindow(w *Workspace) *Window {
	id := model.NewID()
	w.OpenWindow(id)
	return w.window(id)
}

func tabItems(s *Window) []Item {
	items := []Item{}
	for _, tab := range s.Tabs {
		items = append(items, tab.Item)
	}
	return items
}

func writeSession(t *testing.T, w *Workspace) {
	t.Helper()
	if err := w.WriteSession(); err != nil {
		t.Fatal(err)
	}
}

func TestDeletingScratchClosesEveryWindowAndDoesNotReturnAfterRelaunch(t *testing.T) {
	s := newSandbox(t)
	w := s.relaunch()
	first := openWindow(w)
	item := *first.Selection
	second := openWindow(w)
	w.Open(second.ID, item, false)
	w.SetDisplayURL(item, "https://example.com")

	w.RemoveScratch(item)
	if slices.Contains(w.scratch, item) || w.editors[item] != nil || first.tab(item) >= 0 || second.tab(item) >= 0 {
		t.Fatal("the request is still there")
	}
	writeSession(t, w)

	restored := s.relaunch()
	restored.OpenWindow(first.ID)
	if len(restored.window(first.ID).Tabs) != 0 || slices.Contains(restored.scratch, item) {
		t.Fatalf("restored %+v", restored.window(first.ID))
	}
}

func TestRelaunchRestoresWindowsTabsAndDraftsWithoutSendingAnything(t *testing.T) {
	server := testsupport.NewServer(t, nil)
	s := newSandbox(t)
	w := s.relaunch()
	c := s.collection(w, "API")
	session := openWindow(w)
	w.SetDisplayURL(*session.Selection, server.URL+"/scratch")
	a := addRequest(t, w, c, "A", server.URL+"/a")
	b := addRequest(t, w, c, "B", server.URL+"/b")
	w.Open(session.ID, a, false)
	draft(w, w.editor(a), func(d *model.RequestDocument) { d.HTTP.Method = "PUT" })
	w.Open(session.ID, b, true)
	writeSession(t, w)

	relaunched := s.relaunch()
	if got := relaunched.PendingWindows(); !slices.Equal(got, []model.ID{session.ID}) {
		t.Fatalf("pending %v", got)
	}
	relaunched.OpenWindow(session.ID)
	restored := relaunched.window(session.ID)
	if !reflect.DeepEqual(restored.Tabs, session.Tabs) || *restored.Selection != b {
		t.Fatalf("tabs %+v, want %+v", restored.Tabs, session.Tabs)
	}
	if previews := []bool{restored.Tabs[0].Preview, restored.Tabs[1].Preview, restored.Tabs[2].Preview}; !slices.Equal(previews, []bool{false, false, true}) {
		t.Fatalf("previews %v", previews)
	}
	e := relaunched.editor(a)
	if e.Draft.HTTP.Method != "PUT" || !e.hasUnsavedChanges() || e.File.Kind != FileCurrent {
		t.Fatalf("draft %+v", e)
	}
	if len(relaunched.scratch) != 1 || relaunched.editors[relaunched.scratch[0]].Draft.HTTP.URL != server.URL+"/scratch" || len(server.Requests()) != 0 {
		t.Fatalf("scratch %v", relaunched.scratch)
	}
}

func TestTypedCredentialsAreNeverWrittenToTheSession(t *testing.T) {
	s := newSandbox(t)
	w := s.relaunch()
	c := s.collection(w, "API")
	session := openWindow(w)
	typed := w.editors[*session.Selection]
	draft(w, typed, func(d *model.RequestDocument) {
		d.HTTP.Headers = []model.KeyValue{row("Authorization", "Bearer typed-s3cr3t")}
	})
	// A credential the user chose to save in the file is read back from it.
	saved := addRequest(t, w, c, "Saved", "http://localhost/", row("Authorization", "Bearer file-s3cr3t"))
	w.Open(session.ID, saved, false)
	draft(w, w.editor(saved), func(d *model.RequestDocument) { d.HTTP.Method = "PATCH" })

	if got := w.CredentialsLostOnQuit(); !slices.Equal(got, []string{"Authorization (header) in “Untitled Request”"}) {
		t.Fatalf("lost %v", got)
	}
	writeSession(t, w)
	file := filepath.Join(s.support(), sessionFileName)
	text := read(t, file)
	if strings.Contains(text, "typed-s3cr3t") || strings.Contains(text, "file-s3cr3t") {
		t.Fatalf("session %s", text)
	}
	if info, err := os.Stat(file); err != nil || runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v %v", info.Mode(), err)
	}

	relaunched := s.relaunch()
	restored := relaunched.editors[relaunched.scratch[0]]
	if len(restored.Draft.HTTP.Headers) != 1 || restored.Draft.HTTP.Headers[0].Value != "" || !slices.Equal(restored.DroppedCredentials, []string{"Authorization (header)"}) {
		t.Fatalf("scratch %+v", restored)
	}
	again := relaunched.editors[saved]
	if again.Draft.HTTP.Headers[0].Value != "Bearer file-s3cr3t" || again.Draft.HTTP.Method != "PATCH" || len(again.DroppedCredentials) != 0 {
		t.Fatalf("saved %+v", again)
	}
}

func TestADraftWhoseFileChangedWhileTavoWasClosedOpensAsAConflict(t *testing.T) {
	s := newSandbox(t)
	w := s.relaunch()
	c := s.collection(w, "API")
	item := addRequest(t, w, c, "Health", "http://localhost/health")
	draft(w, w.editor(item), func(d *model.RequestDocument) { d.HTTP.Method = "PUT" })
	writeSession(t, w)
	file := fileOf(t, c, item)
	external := strings.Replace(read(t, file), "/health", "/status", 1)
	if external == read(t, file) {
		// The slash is written escaped.
		external = strings.Replace(read(t, file), `\/health`, `\/status`, 1)
	}
	write(t, file, external)

	relaunched := s.relaunch()
	e := relaunched.editor(item)
	if e.File.Kind != FileChanged || e.Draft.HTTP.Method != "PUT" || !e.hasUnsavedChanges() {
		t.Fatalf("editor %+v", e)
	}
	relaunched.Save(item)
	if e.SavePrompt == nil || e.SavePrompt.Kind != SaveConflict || !e.SavePrompt.CanReplace || read(t, file) != external {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if _, ok := relaunched.Commit(item, e.SavePrompt.Pending, CommitOptions{Replacing: true}); !ok {
		t.Fatalf("prompt %+v", e.SavePrompt)
	}
	if !strings.Contains(read(t, file), `"method" : "PUT"`) || e.File.Kind != FileCurrent || e.hasUnsavedChanges() {
		t.Fatalf("editor %+v", e)
	}
}

func copyTree(t *testing.T, from, to string) {
	t.Helper()
	if err := os.CopyFS(to, os.DirFS(from)); err != nil {
		t.Fatal(err)
	}
}

func TestAMovedCollectionCanBeRelinkedAndKeepsItsSecrets(t *testing.T) {
	s := newSandbox(t)
	w := s.relaunch()
	c := s.collection(w, "API")
	token := secret("token")
	saveBindings(t, w, c, token)
	w.SetSecretValue(collectionScope, c.ID, token.ID, "kept")
	// Copied elsewhere and the original deleted: it can't be followed.
	copyTree(t, s.path("API"), s.path("Elsewhere"))
	if err := os.RemoveAll(s.path("API")); err != nil {
		t.Fatal(err)
	}

	relaunched := s.relaunch()
	known := relaunched.collections[0]
	if known.Snapshot != nil {
		t.Fatal("the deleted folder was read")
	}
	if _, ok := relaunched.AddCollection(s.path("Elsewhere"), ""); ok || relaunched.collectionPrompt == nil || !relaunched.collectionPrompt.CanRelink {
		t.Fatalf("prompt %+v", relaunched.collectionPrompt)
	}
	id, ok := relaunched.AddCollection(s.path("Elsewhere"), Relink)
	if !ok || id != known.ID || relaunched.secretState(account(token.ID, false, known)) != (presence{}) {
		t.Fatalf("relinked %v %v", id, ok)
	}

	// A copy of a collection that is open starts without this computer's values.
	copyTree(t, s.path("Elsewhere"), s.path("Copy"))
	if _, ok := relaunched.AddCollection(s.path("Copy"), ""); ok || relaunched.collectionPrompt == nil || relaunched.collectionPrompt.CanRelink {
		t.Fatalf("prompt %+v", relaunched.collectionPrompt)
	}
	separate, ok := relaunched.AddCollection(s.path("Copy"), Separate)
	if !ok || separate == known.ID || !relaunched.secretState(account(token.ID, false, relaunched.collection(separate))).missing {
		t.Fatalf("separate %v %v", separate, ok)
	}
}

// The Swift app's local.json holds a bookmark, which Tavo no longer resolves: the path is used.
func TestCollectionsSavedByTheFirstVersionAreKept(t *testing.T) {
	s := newSandbox(t)
	if _, err := storage.Create(s.path("API"), "API", model.NewID(), storage.Options{}); err != nil {
		t.Fatal(err)
	}
	local := jsonfile.Object{"globals": []any{}, "collections": []any{jsonfile.Object{
		"id": model.NewID(), "bookmark": "Ym9va21hcms=", "path": s.path("API"), "overrides": jsonfile.Object{}, "inSidebar": true,
	}}}
	if err := storage.WriteLocalFile(s.support(), storage.StateFileName, local); err != nil {
		t.Fatal(err)
	}
	w := s.relaunch()
	if len(w.collections) != 1 || w.collections[0].Name() != "API" || w.collections[0].Path != s.path("API") {
		t.Fatalf("collections %+v, alert %q", w.collections, w.alert)
	}
	if !strings.Contains(read(t, filepath.Join(s.support(), storage.StateFileName)), "Ym9va21hcms=") {
		t.Fatal("the bookmark was dropped")
	}
}

func TestPreviewTabsAreReplacedUntilEditedAndDirtyTabsAskBeforeClosing(t *testing.T) {
	s := newSandbox(t)
	w := s.model()
	c := s.collection(w, "API")
	a := addRequest(t, w, c, "A", "http://localhost/a")
	b := addRequest(t, w, c, "B", "http://localhost/b")
	third := addRequest(t, w, c, "C", "http://localhost/c")
	session := openWindow(w)
	first := *session.Selection
	expectTabs := func(want ...Item) {
		t.Helper()
		if got := tabItems(session); !slices.Equal(got, want) {
			t.Fatalf("tabs %v, want %v", got, want)
		}
	}

	w.Open(session.ID, a, true)
	w.Open(session.ID, b, true)
	expectTabs(first, b)
	if w.editors[a] != nil {
		t.Fatal("the replaced preview is still open")
	}
	draft(w, w.editor(b), func(d *model.RequestDocument) { d.HTTP.Method = "DELETE" })
	w.Open(session.ID, third, true)
	expectTabs(first, b, third)
	if !w.closingNeedsConfirmation(session, b) || w.closingNeedsConfirmation(session, third) {
		t.Fatal("confirmation")
	}

	w.RequestClose(session.ID, third)
	if !session.selects(b) {
		t.Fatalf("selection %v", session.Selection)
	}
	w.ReopenClosedTab(session.ID)
	expectTabs(first, b, third)
	if session.Tabs[2].Preview || !session.selects(third) {
		t.Fatalf("tabs %+v", session.Tabs)
	}

	// Closing without discarding keeps unsaved work; Don't Save drops it and leaves the file alone.
	file := fileOf(t, c, b)
	before := read(t, file)
	w.inWindow(session.ID, func(s *Window) { w.closeIn(s, b, false) })
	if e := w.editors[b]; e == nil || e.Draft.HTTP.Method != "DELETE" {
		t.Fatal("unsaved work was dropped")
	}
	w.Open(session.ID, b, false)
	w.RequestClose(session.ID, b)
	if session.Closing == nil || *session.Closing != b {
		t.Fatal("not asked")
	}
	w.DiscardAndClose(session.ID, b)
	if w.editors[b] != nil || session.Closing != nil || read(t, file) != before {
		t.Fatal("not discarded")
	}
}
