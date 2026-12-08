package workspace_test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gbvillarinho/tavo/internal/desktop"
	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/secrets"
	"github.com/gbvillarinho/tavo/internal/workspace"
)

func TestTheWatcherPicksUpAnEditMadeByAnotherProgram(t *testing.T) {
	directory := t.TempDir()
	w := workspace.New(workspace.Options{SupportDirectory: filepath.Join(directory, "Support"), Secrets: secrets.NewMemory(), Watch: desktop.Watch})
	t.Cleanup(w.Close)
	root := filepath.Join(directory, "API")
	collection, err := w.CreateCollection(root)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := w.CreateRequest(model.NewID(), collection, nil); !ok {
		t.Fatal("no request")
	}
	item, relative := w.RequestForTest(collection)
	w.DraftForTest(item)
	file := filepath.Join(root, relative)
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(file, []byte(strings.Replace(string(data), "Untitled Request", "Renamed elsewhere", 1)), 0o644); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(30 * time.Second)
	for {
		name, unsaved := w.DraftForTest(item)
		if name == "Renamed elsewhere" {
			if unsaved {
				t.Fatal("marked unsaved")
			}
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("not picked up: %q", name)
		}
		time.Sleep(50 * time.Millisecond)
	}
}
