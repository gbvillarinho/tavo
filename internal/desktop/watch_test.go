package desktop

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func watched(t *testing.T, root string) (<-chan struct{}, func()) {
	t.Helper()
	changes := make(chan struct{}, 1)
	stop, err := Watch(root, func() {
		select {
		case changes <- struct{}{}:
		default:
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(stop)
	return changes, stop
}

func expectChange(t *testing.T, changes <-chan struct{}) {
	t.Helper()
	select {
	case <-changes:
	case <-time.After(30 * time.Second):
		t.Fatal("no change reported")
	}
}

func TestTheWatcherReportsChangesAndEndsWhenStopped(t *testing.T) {
	root := t.TempDir()
	changes, stop := watched(t, root)
	if err := os.MkdirAll(filepath.Join(root, "nested"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "nested", "a.request.json"), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	expectChange(t, changes)
	stop()
	// At most the one batch already on its way, then nothing.
	select {
	case <-changes:
	case <-time.After(settle):
	}
	if err := os.WriteFile(filepath.Join(root, "b.request.json"), []byte("{}"), 0o644); err != nil {
		t.Fatal(err)
	}
	select {
	case <-changes:
		t.Fatal("a stopped watcher reported a change")
	case <-time.After(3 * settle):
	}
}

func TestTheWatcherReportsTheRootBeingMoved(t *testing.T) {
	directory := t.TempDir()
	root := filepath.Join(directory, "api")
	if err := os.MkdirAll(root, 0o755); err != nil {
		t.Fatal(err)
	}
	changes, _ := watched(t, root)
	if err := os.Rename(root, filepath.Join(directory, "moved")); err != nil {
		t.Fatal(err)
	}
	expectChange(t, changes)
}
