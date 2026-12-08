package storage

import (
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/gbvillarinho/tavo/internal/model"
)

type fixture struct {
	root, journal, trash string
	store                *Store
	ids                  map[string]model.ID
}

// newFixture builds root: A (1024), B (1025), folder F (2048) holding C (1024) and D (1025), and
// environment E. A and B leave no gap, so inserting between them renumbers siblings: a multi-step operation.
func newFixture(t *testing.T) fixture {
	t.Helper()
	directory := t.TempDir()
	f := fixture{
		root:    filepath.Join(directory, "api"),
		journal: filepath.Join(directory, "journal"),
		trash:   filepath.Join(directory, "trash"),
		ids:     map[string]model.ID{},
	}
	if _, err := Create(f.root, "API", model.NewID(), Options{}); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"A", "B", "F", "C", "D", "E"} {
		f.ids[name] = model.NewID()
	}
	request := func(name string, order int) string {
		return fmt.Sprintf(`{"schemaVersion": 1, "id": "%s", "name": "%s", "order": %d, "protocol": "http", "http": {"url": "http://x/%s"}}`, f.ids[name], name, order, name)
	}
	writeTestFile(t, f.root, "a.request.json", request("A", 1024))
	writeTestFile(t, f.root, "b.request.json", request("B", 1025))
	writeTestFile(t, f.root, "f/folder.json", fmt.Sprintf(`{"schemaVersion": 1, "id": "%s", "name": "F", "order": 2048}`, f.ids["F"]))
	writeTestFile(t, f.root, "f/c.request.json", request("C", 1024))
	writeTestFile(t, f.root, "f/d.request.json", request("D", 1025))
	writeTestFile(t, f.root, "environments/e.env.json", fmt.Sprintf(`{"schemaVersion": 1, "id": "%s", "name": "E", "order": 0}`, f.ids["E"]))
	f.store = f.open(t)
	return f
}

func (f fixture) open(t *testing.T) *Store {
	t.Helper()
	os.MkdirAll(f.trash, 0o755)
	store, err := Open(f.root, Options{JournalDirectory: f.journal, Trash: func(path string) error {
		return os.Rename(path, filepath.Join(f.trash, filepath.Base(path)))
	}})
	if err != nil {
		t.Fatal(err)
	}
	return store
}

func (f fixture) id(name string) *model.ID {
	id := f.ids[name]
	return &id
}

// tree is every file and directory under root (hidden ones included), with file bytes.
func tree(t *testing.T, root string) map[string]string {
	t.Helper()
	result := map[string]string{}
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil || path == root {
			return err
		}
		rel, _ := filepath.Rel(root, path)
		if d.IsDir() {
			result[rel] = "<dir>"
			return nil
		}
		data, err := os.ReadFile(path)
		result[rel] = string(data)
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return result
}

func journalIsEmpty(t *testing.T, dir string) bool {
	t.Helper()
	entries, _ := os.ReadDir(dir)
	return len(entries) == 0
}

var operations = map[string]struct {
	setUp func(t *testing.T, f fixture)
	run   func(f fixture) error
}{
	"move across folders":   {run: func(f fixture) error { return f.store.Move(f.ids["C"], nil, 1) }},
	"reorder within folder": {run: func(f fixture) error { return f.store.Move(f.ids["D"], f.id("F"), 0) }},
	"move folder": {
		setUp: func(t *testing.T, f fixture) {
			if _, err := f.store.CreateFolder("Target", nil); err != nil {
				t.Fatal(err)
			}
		},
		run: func(f fixture) error {
			for _, folder := range f.store.Snapshot().Folders {
				if folder.Manifest.Name == "Target" {
					id := folder.ID()
					return f.store.Move(f.ids["F"], &id, 0)
				}
			}
			return errors.New("no Target folder")
		},
	},
	"duplicate request": {run: func(f fixture) error { _, err := f.store.DuplicateRequest(f.ids["A"]); return err }},
	"duplicate folder":  {run: func(f fixture) error { _, err := f.store.DuplicateFolder(f.ids["F"]); return err }},
	"create folder":     {run: func(f fixture) error { _, err := f.store.CreateFolder("New", f.id("F")); return err }},
	"move environment": {
		setUp: func(t *testing.T, f fixture) {
			if _, err := f.store.SaveEnvironment(model.EnvironmentDocument{ID: model.NewID(), Name: "Z"}, SaveOptions{}); err != nil {
				t.Fatal(err)
			}
		},
		run: func(f fixture) error { return f.store.MoveEnvironment(f.ids["E"], 1) },
	},
}

// A crash before the last step is undone exactly: recovery restores the bytes from before the
// operation. A crash after every step, with only the record left to remove, keeps the result.
func TestACrashAtAnyStepRecoversToACommittedState(t *testing.T) {
	for name, op := range operations {
		t.Run(name, func(t *testing.T) {
			type outcome struct{ restored, kept bool }
			var outcomes []outcome
			for crashPoint := 0; ; crashPoint++ {
				if crashPoint >= 20 {
					t.Fatal("the operation never completed")
				}
				f := newFixture(t)
				if op.setUp != nil {
					op.setUp(t, f)
				}
				before := tree(t, f.root)
				f.store.SimulateCrash(crashPoint)
				err := op.run(f)
				if err == nil {
					break
				}
				if !errors.As(err, new(simulatedCrash)) {
					t.Fatalf("crash after %d steps: %v", crashPoint, err)
				}
				atCrash := tree(t, f.root)

				issues, err := f.open(t).RecoverInterruptedOperations()
				if err != nil || len(issues) != 0 {
					t.Errorf("crash after %d steps: recovery %v %v", crashPoint, err, issues)
				}
				after := tree(t, f.root)
				for path := range after {
					if strings.Contains(path, ".tavo-staging") {
						t.Errorf("crash after %d steps: staging left behind: %s", crashPoint, path)
					}
				}
				if !journalIsEmpty(t, f.journal) {
					t.Errorf("crash after %d steps: journal not removed", crashPoint)
				}
				outcomes = append(outcomes, outcome{maps.Equal(after, before), maps.Equal(after, atCrash) && !maps.Equal(atCrash, before)})
			}
			// At least one step, plus the point where every step was applied.
			if len(outcomes) < 2 {
				t.Fatalf("only %d crash points", len(outcomes))
			}
			for steps, o := range outcomes[:len(outcomes)-1] {
				if !o.restored {
					t.Errorf("crash after %d steps was not undone", steps)
				}
			}
			if !outcomes[len(outcomes)-1].kept {
				t.Errorf("crash after all %d steps did not keep the result", len(outcomes)-1)
			}
		})
	}
}

func TestRecoveryLeavesFilesChangedAfterTheCrashAlone(t *testing.T) {
	f := newFixture(t)
	// Renumber B, renumber F, rename C: stop before C's order is written.
	f.store.SimulateCrash(3)
	if err := f.store.Move(f.ids["C"], nil, 1); !errors.As(err, new(simulatedCrash)) {
		t.Fatalf("got %v", err)
	}
	external := strings.ReplaceAll(readTestFile(t, f.root, "b.request.json"), `"B"`, `"B edited elsewhere"`)
	writeTestFile(t, f.root, "b.request.json", external)

	reopened := f.open(t)
	issues, err := reopened.RecoverInterruptedOperations()
	if err != nil || len(issues) != 1 || issues[0].Path != "b.request.json" {
		t.Errorf("issues %v %v", issues, err)
	}
	if readTestFile(t, f.root, "b.request.json") != external {
		t.Error("the external edit was undone")
	}
	// The other steps were undone: C is back in its folder.
	if c, _ := reopened.Snapshot().Request(f.ids["C"]); c.RelativePath != "f/c.request.json" {
		t.Errorf("C is at %q", c.RelativePath)
	}
}

func TestAChangeFoundBeforeTheFirstStepMeansNothingIsWritten(t *testing.T) {
	f := newFixture(t)
	writeTestFile(t, f.root, "b.request.json", fmt.Sprintf(`{"schemaVersion": 1, "id": "%s", "name": "B changed", "order": 1025, "protocol": "http"}`, f.ids["B"]))
	before := tree(t, f.root)
	wantKind(t, f.store.Move(f.ids["C"], nil, 1), ModifiedExternally, "b.request.json")
	if !maps.Equal(tree(t, f.root), before) || !journalIsEmpty(t, f.journal) {
		t.Error("something was written")
	}
}

func TestTheJournalHoldsNoFileContentsAndIsPrivate(t *testing.T) {
	f := newFixture(t)
	c, _ := f.store.Snapshot().Request(f.ids["C"])
	doc := c.Document
	doc.HTTP.Headers = []model.KeyValue{{Name: "Authorization", Value: "Bearer journal-s3cr3t", Enabled: true}}
	mustSave(t, f.store, doc, SaveOptions{AllowSensitiveValues: true})

	f.store.SimulateCrash(3)
	if err := f.store.Move(f.ids["C"], nil, 1); !errors.As(err, new(simulatedCrash)) {
		t.Fatalf("got %v", err)
	}
	entries, _ := os.ReadDir(f.journal)
	if len(entries) != 1 {
		t.Fatalf("journal holds %d records", len(entries))
	}
	record := filepath.Join(f.journal, entries[0].Name())
	data, _ := os.ReadFile(record)
	if strings.Contains(string(data), "journal-s3cr3t") {
		t.Error("the journal holds a credential")
	}
	if p := permissions(t, record); p != 0o600 {
		t.Errorf("record mode %o", p)
	}
	if p := permissions(t, f.journal); p != 0o700 {
		t.Errorf("journal directory mode %o", p)
	}
}

func TestOperationsNeedAJournal(t *testing.T) {
	store, _ := newCollection(t) // opened without a journal directory, as the CLI does
	if _, err := store.CreateFolder("New", nil); KindOf(err) != WriteFailed {
		t.Errorf("got %v", err)
	}
}

func TestMovedAndReorderedItemsKeepTheirIDsAndLandWhereAsked(t *testing.T) {
	f := newFixture(t)
	if err := f.store.Move(f.ids["C"], nil, 1); err != nil {
		t.Fatal(err)
	}
	snapshot := f.store.Snapshot()
	if got := ids(snapshot.Children(nil)); !slices.Equal(got, []model.ID{f.ids["A"], f.ids["C"], f.ids["B"], f.ids["F"]}) {
		t.Errorf("root order %v", got)
	}
	if c, _ := snapshot.Request(f.ids["C"]); c.RelativePath != "c.request.json" {
		t.Errorf("C at %q", c.RelativePath)
	}
	if err := f.store.Move(f.ids["F"], nil, 0); err != nil {
		t.Fatal(err)
	}
	if first := f.store.Snapshot().Children(nil)[0].ID(); first != f.ids["F"] {
		t.Errorf("first is %v", first)
	}
	if err := f.store.Move(f.ids["F"], f.id("F"), 0); KindOf(err) != InvalidMove {
		t.Errorf("moving a folder into itself: %v", err)
	}
}

func TestAReorderChangesOnlyTheOrderLine(t *testing.T) {
	f := newFixture(t)
	before := readTestFile(t, f.root, "f/d.request.json")
	if err := f.store.Move(f.ids["D"], f.id("F"), 0); err != nil {
		t.Fatal(err)
	}
	after := readTestFile(t, f.root, "f/d.request.json")
	if strings.Replace(after, `"order": 0`, `"order": 1025`, 1) != before {
		t.Errorf("before %s\nafter %s", before, after)
	}
}

func TestDuplicatesGetNewIDsAndSitAfterTheOriginal(t *testing.T) {
	f := newFixture(t)
	duplicate, err := f.store.DuplicateFolder(f.ids["F"])
	if err != nil {
		t.Fatal(err)
	}
	snapshot := f.store.Snapshot()
	root := ids(snapshot.Children(nil))
	if duplicate.Manifest.Name != "F copy" || !slices.Equal(root[len(root)-2:], []model.ID{f.ids["F"], duplicate.ID()}) {
		t.Errorf("duplicate %+v, root %v", duplicate.Manifest, root)
	}
	copied := ids(snapshot.Children(&duplicate.Manifest.ID))
	if len(copied) != 2 || slices.Contains(copied, f.ids["C"]) || slices.Contains(copied, f.ids["D"]) || len(snapshot.Issues) != 0 {
		t.Errorf("copied %v, issues %v", copied, snapshot.Issues)
	}

	request, err := f.store.DuplicateRequest(f.ids["A"])
	if err != nil {
		t.Fatal(err)
	}
	if root := ids(f.store.Snapshot().Children(nil)); request.Document.Name != "A copy" || !slices.Equal(root[:2], []model.ID{f.ids["A"], request.ID()}) {
		t.Errorf("duplicate %q, root %v", request.Document.Name, root)
	}
}

func TestTrashedItemsLeaveTheCollection(t *testing.T) {
	f := newFixture(t)
	if err := f.store.Trash(f.ids["F"]); err != nil {
		t.Fatal(err)
	}
	snapshot := f.store.Snapshot()
	if _, ok := snapshot.Folder(f.ids["F"]); ok {
		t.Error("F is still there")
	}
	if _, ok := snapshot.Request(f.ids["C"]); ok {
		t.Error("C is still there")
	}
	if _, err := os.Stat(filepath.Join(f.trash, "f", "c.request.json")); err != nil {
		t.Errorf("not in the trash: %v", err)
	}
}

func TestAnEnvironmentDeletedToTheTrashCanBeRestored(t *testing.T) {
	f := newFixture(t)
	if err := f.store.TrashEnvironment(f.ids["E"], ""); err != nil {
		t.Fatal(err)
	}
	if len(f.store.Snapshot().Environments) != 0 {
		t.Error("the environment is still there")
	}
	if _, err := os.Stat(filepath.Join(f.trash, "e.env.json")); err != nil {
		t.Errorf("not in the trash: %v", err)
	}
}

func TestTrashRefusesAFileChangedElsewhere(t *testing.T) {
	f := newFixture(t)
	writeTestFile(t, f.root, "a.request.json", strings.ReplaceAll(readTestFile(t, f.root, "a.request.json"), `"A"`, `"A2"`))
	wantKind(t, f.store.Trash(f.ids["A"]), ModifiedExternally, "a.request.json")
	if _, err := os.Stat(filepath.Join(f.root, "a.request.json")); err != nil {
		t.Error("the changed file was trashed")
	}
}

func TestPlacement(t *testing.T) {
	cases := []struct {
		index      int
		orders     []int
		order      int
		renumbered map[int]int
	}{
		{0, nil, 1024, nil},
		{1, []int{1024}, 2048, nil},
		{0, []int{1024}, 0, nil},
		{1, []int{1024, 2048}, 1536, nil},
		{1, []int{1024, 1025}, 2048, map[int]int{1: 3072}},
		{0, []int{5, 6}, -1019, nil},
		{2, []int{5, 6, 7}, 3072, map[int]int{0: 1024, 1: 2048, 2: 4096}},
		{9, []int{1024}, 2048, nil},
	}
	for _, c := range cases {
		order, renumbered := placement(c.index, c.orders)
		if order != c.order || !maps.Equal(renumbered, c.renumbered) && len(renumbered)+len(c.renumbered) > 0 {
			t.Errorf("placement(%d, %v) = %d %v, want %d %v", c.index, c.orders, order, renumbered, c.order, c.renumbered)
		}
	}
}

func ids(nodes []Node) []model.ID {
	out := make([]model.ID, len(nodes))
	for i, n := range nodes {
		out[i] = n.ID()
	}
	return out
}
