package workspace

import (
	"io/fs"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/storage"
	"github.com/gbvillarinho/tavo/internal/testsupport"
)

// sandbox is a temporary folder, a private support directory, a fake Trash and an in-memory credential
// store for one test.
type sandbox struct {
	t         *testing.T
	directory string
	secrets   *secrets.Memory
}

func newSandbox(t *testing.T) *sandbox {
	t.Helper()
	// The canonical spelling, as the app reports paths.
	directory, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	return &sandbox{t: t, directory: directory, secrets: secrets.NewMemory()}
}

func (s *sandbox) path(name string) string { return filepath.Join(s.directory, name) }
func (s *sandbox) support() string         { return s.path("Support") }

// model is a workspace as a new process would create it, sharing this sandbox's disk and credential store.
// Collections are not watched: tests rescan explicitly.
func (s *sandbox) model() *Workspace {
	w := New(Options{
		SupportDirectory: s.support(), Secrets: s.secrets,
		Trash: func(path string) error {
			trash, err := os.MkdirTemp(s.t.TempDir(), "trash")
			if err != nil {
				return err
			}
			return os.Rename(path, filepath.Join(trash, filepath.Base(path)))
		},
	})
	s.t.Cleanup(w.Close)
	return w
}

// relaunch is a second model restored the way the app does it at launch.
func (s *sandbox) relaunch() *Workspace {
	w := s.model()
	w.Restore()
	return w
}

func (s *sandbox) collection(w *Workspace, name string) *Collection {
	s.t.Helper()
	id, err := w.CreateCollection(s.path(name))
	if err != nil {
		s.t.Fatal(err)
	}
	return w.collection(id)
}

func (s *sandbox) requestFiles(c *Collection) []string {
	s.t.Helper()
	files, err := filepath.Glob(filepath.Join(c.Path, "*.request.json"))
	if err != nil {
		s.t.Fatal(err)
	}
	slices.Sort(files)
	return files
}

// addRequest writes a request straight to the collection, as another program would, and rescans.
func addRequest(t *testing.T, w *Workspace, c *Collection, name, url string, headers ...model.KeyValue) Item {
	t.Helper()
	http := model.NewHTTPRequest()
	http.URL, http.Headers = url, append([]model.KeyValue{}, headers...)
	document := newDocument()
	document.Name, document.HTTP = name, http
	entry, err := c.store.SaveRequest(document, storage.SaveOptions{AllowSensitiveValues: true})
	if err != nil {
		t.Fatal(err)
	}
	w.Refresh(c.ID)
	return Item{Collection: c.ID, Request: entry.Document.ID}
}

func fileOf(t *testing.T, c *Collection, item Item) string {
	t.Helper()
	entry, ok := c.Snapshot.Request(item.Request)
	if !ok {
		t.Fatalf("no request %v", item)
	}
	return filepath.Join(c.Path, filepath.FromSlash(entry.RelativePath))
}

func read(t *testing.T, path string) string {
	t.Helper()
	return string(testsupport.ReadFile(t, path))
}

func write(t *testing.T, path, text string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// allText is every file under a directory, for "this value appears nowhere" checks.
func allText(t *testing.T, directory string) string {
	t.Helper()
	var text strings.Builder
	err := filepath.WalkDir(directory, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || !entry.Type().IsRegular() {
			return err
		}
		data, err := os.ReadFile(path)
		text.Write(data)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return text.String()
}

// scratch is a new scratch request whose URL field was given url.
func scratch(w *Workspace, url string) *Editor {
	item := w.NewScratch()
	w.SetDisplayURL(item, url)
	return w.editors[item]
}

// draft changes an editor's draft as typing in the view does.
func draft(w *Workspace, e *Editor, change func(*model.RequestDocument)) {
	document := e.Draft
	document.HTTP.Query = slices.Clone(document.HTTP.Query)
	document.HTTP.Headers = slices.Clone(document.HTTP.Headers)
	change(&document)
	w.UpdateDraft(e.Item, document)
}

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}

func literal(name, value string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Value: value, Enabled: true}
}

func secret(name string) model.VariableBinding {
	return model.VariableBinding{ID: model.NewID(), Name: name, Secret: true, Enabled: true}
}

func values(bindings []model.VariableBinding) []string {
	out := []string{}
	for _, b := range bindings {
		out = append(out, b.Value)
	}
	return out
}

func wait(t *testing.T, done <-chan struct{}) {
	t.Helper()
	if done == nil {
		t.Fatal("nothing was sent")
	}
	select {
	case <-done:
	case <-time.After(30 * time.Second):
		t.Fatal("the send did not end")
	}
}

func send(t *testing.T, w *Workspace, item Item) {
	t.Helper()
	wait(t, w.Send(item, false))
}

// withheldServer accepts requests and never answers; each arrival is signalled.
func withheldServer(t *testing.T) (*testsupport.Server, <-chan struct{}) {
	arrivals := make(chan struct{}, 8)
	server := testsupport.NewServer(t, func(testsupport.Captured) testsupport.Reply {
		arrivals <- struct{}{}
		return testsupport.Reply{Withhold: true}
	})
	return server, arrivals
}

func targets(server *testsupport.Server) []string {
	out := []string{}
	for _, r := range server.Requests() {
		out = append(out, r.Target)
	}
	return out
}

func unusedPort(t *testing.T) string {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	return strconv.Itoa(port)
}
