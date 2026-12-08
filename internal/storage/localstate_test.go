package storage

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

func TestLocalStateIsPrivateEvenIfItWasWidened(t *testing.T) {
	support := filepath.Join(t.TempDir(), "Tavo")
	manifest, environment, override := model.NewID(), model.NewID(), model.NewID()
	state := LocalState{
		Collections: []LocalCollection{{ID: model.NewID(), ManifestID: &manifest, Bookmark: "AQI=", Path: "/tmp/api", ActiveEnvironment: &environment, Overrides: map[string]string{override.String(): "local"}, InSidebar: true}},
		Globals:     []model.VariableBinding{{ID: model.NewID(), Name: "user", Value: "ada", Enabled: true}},
	}
	var read LocalState
	if found, err := ReadLocalFile(support, StateFileName, &read); found || err != nil {
		t.Fatalf("before writing: found=%v err=%v", found, err)
	}
	if err := WriteLocalFile(support, StateFileName, state.Object()); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(support, StateFileName)
	os.Chmod(file, 0o644)
	os.Chmod(support, 0o755)
	if err := WriteLocalFile(support, StateFileName, state.Object()); err != nil {
		t.Fatal(err)
	}
	if p := permissions(t, file); p != 0o600 {
		t.Errorf("file mode %o", p)
	}
	if p := permissions(t, support); p != 0o700 {
		t.Errorf("directory mode %o", p)
	}
	if found, err := ReadLocalFile(support, StateFileName, &read); !found || err != nil || !reflect.DeepEqual(read, state) {
		t.Errorf("read back %+v (found=%v err=%v)", read, found, err)
	}
	if got := state.Collections[0].OverrideValues(); got[override] != "local" || len(got) != 1 {
		t.Errorf("overrides %v", got)
	}
}

// A local.json the Swift app wrote (base64 bookmark, optional keys absent) reads as is.
func TestLocalStateWrittenByTheSwiftAppReads(t *testing.T) {
	support := t.TempDir()
	writeTestFile(t, support, StateFileName, `{
  "collections" : [
    {
      "bookmark" : "Ym9vaw==",
      "id" : "0B6F2C1E-3D8A-4E5B-9C7D-1A2B3C4D5E6F",
      "inSidebar" : false,
      "overrides" : {

      },
      "path" : "/Users/someone/api"
    }
  ],
  "globals" : [

  ]
}
`)
	var state LocalState
	if found, err := ReadLocalFile(support, StateFileName, &state); !found || err != nil {
		t.Fatalf("found=%v err=%v", found, err)
	}
	c := state.Collections[0]
	if c.ID != collectionID || c.Bookmark != "Ym9vaw==" || c.ManifestID != nil || c.InSidebar || c.Path != "/Users/someone/api" {
		t.Errorf("got %+v", c)
	}
	if found, _ := state.CollectionAt("/Users/someone/api"); found.ID != collectionID {
		t.Error("CollectionAt missed it")
	}
	// Written back, it is byte-identical.
	if err := WriteLocalFile(support, StateFileName, state.Object()); err != nil {
		t.Fatal(err)
	}
	if got := readTestFile(t, support, StateFileName); got[:len(`{
  "collections"`)] != "{\n  \"collections\"" || !strings.Contains(got, `"overrides" : {

      }`) {
		t.Errorf("rewritten:\n%s", got)
	}
}

func TestAnUnreadableLocalFileIsAnError(t *testing.T) {
	support := t.TempDir()
	writeTestFile(t, support, StateFileName, "{ broken")
	var state LocalState
	if found, err := ReadLocalFile(support, StateFileName, &state); !found || err == nil {
		t.Errorf("found=%v err=%v", found, err)
	}
}

func TestSupportDirectoryCanBeOverridden(t *testing.T) {
	t.Setenv("TAVO_SUPPORT_DIRECTORY", "/somewhere/else")
	if dir, err := SupportDirectory(); err != nil || dir != "/somewhere/else" {
		t.Errorf("got %q %v", dir, err)
	}
	if JournalDirectory("/x") != filepath.Join("/x", "Journal") {
		t.Error("journal directory")
	}
}
