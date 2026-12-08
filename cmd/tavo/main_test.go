package main

import (
	"bytes"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// The tests run the built tavo binary as a subprocess, the way a CI job would.
var binary string

func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "tavo-cli")
	if err != nil {
		panic(err)
	}
	binary = filepath.Join(dir, "tavo")
	if runtime.GOOS == "windows" {
		binary += ".exe"
	}
	if out, err := exec.Command("go", "build", "-o", binary, ".").CombinedOutput(); err != nil {
		panic(string(out))
	}
	code := m.Run()
	os.RemoveAll(dir)
	os.Exit(code)
}

type result struct {
	status int
	stdout []byte
	stderr string
}

// tavo runs the binary. support is the private local directory the CLI reads (local.json); by default
// one that doesn't exist, so the developer's own Tavo state never leaks into a test.
func tavo(t *testing.T, support string, env []string, args ...string) result {
	t.Helper()
	if support == "" {
		support = filepath.Join(t.TempDir(), "absent")
	}
	command := exec.Command(binary, args...)
	command.Env = append(append(os.Environ(), env...), "TAVO_SUPPORT_DIRECTORY="+support)
	var out, errOut bytes.Buffer
	command.Stdout, command.Stderr = &out, &errOut
	err := command.Run()
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		t.Fatal(err)
	}
	return result{command.ProcessState.ExitCode(), out.Bytes(), errOut.String()}
}

func (r result) expect(t *testing.T, status int, inStderr ...string) result {
	t.Helper()
	if r.status != status {
		t.Fatalf("exit %d, want %d: %s", r.status, status, r.stderr)
	}
	for _, text := range inStderr {
		if !strings.Contains(r.stderr, text) {
			t.Fatalf("stderr lacks %q: %s", text, r.stderr)
		}
	}
	return r
}

func newStore(t *testing.T, root string) *storage.Store {
	t.Helper()
	store, err := storage.Create(root, "API", model.NewID(), storage.Options{})
	if err != nil {
		t.Fatal(err)
	}
	return store
}

func save(t *testing.T, store *storage.Store, request model.HTTPRequest) model.ID {
	t.Helper()
	if request.Method == "" {
		request.Method = "GET"
	}
	if request.Body.Type == "" {
		request.Body.Type = model.BodyNone
	}
	entry, err := store.SaveRequest(model.RequestDocument{ID: model.NewID(), Name: "Request", Auth: model.Auth{Type: model.AuthInherit}, HTTP: request}, storage.SaveOptions{})
	if err != nil {
		t.Fatal(err)
	}
	return entry.ID()
}

// collection creates a collection holding one request and returns its path and the request's id.
func collection(t *testing.T, dir string, request model.HTTPRequest) (string, string) {
	t.Helper()
	root := filepath.Join(dir, "api")
	store := newStore(t, root)
	return root, save(t, store, request).String()
}

func row(name, value string) model.KeyValue {
	return model.KeyValue{Name: name, Value: value, Enabled: true}
}
