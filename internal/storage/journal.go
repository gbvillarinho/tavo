package storage

import (
	"encoding/json"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strconv"

	"github.com/gbvillarinho/tavo/internal/model"
)

// journalRecord is the intent of one multi-file operation, written before its first step and removed
// after its last.
//
// It records paths, order values and fingerprints only, never file contents, so it can't hold
// credentials. Each step is one atomic rename or file replacement. If Tavo stops before the record is
// removed, recovery undoes the steps that were applied, unless the last step was already applied (then
// the operation was complete and only its record remained). The JSON shape is the Swift app's, so a
// record left by either app is recovered by the other.
type journalRecord struct {
	ID    model.ID      `json:"id"`
	Root  string        `json:"root"`
	Steps []journalStep `json:"steps"`
}

// journalStep is one of four steps; exactly one field is set.
type journalStep struct {
	// Reorder rewrites Path with a new order; From is the previous order.
	Reorder *reorderStep `json:"reorder,omitempty"`
	// Rename renames a file or folder directory.
	Rename *renameStep `json:"rename,omitempty"`
	// Add creates a new file.
	Add *addStep `json:"add,omitempty"`
	// CreateDirectory builds a directory at the hidden Staging path, then renames it to Final.
	CreateDirectory *createDirectoryStep `json:"createDirectory,omitempty"`
}

type digest struct {
	Digest Fingerprint `json:"digest"`
}

type reorderStep struct {
	Path   string `json:"path"`
	Kind   string `json:"kind"` // "request", "folder" or "environment"
	From   int    `json:"from"`
	Before digest `json:"before"`
	After  digest `json:"after"`
}

type renameStep struct {
	From string `json:"from"`
	To   string `json:"to"`
	// Checked is the file whose fingerprint was verified first (the file itself, or the folder's
	// folder.json), relative to From.
	Checked  string `json:"checked"`
	Expected digest `json:"expected"`
}

type addStep struct {
	Path  string `json:"path"`
	After digest `json:"after"`
}

type createDirectoryStep struct {
	Staging string `json:"staging"`
	Final   string `json:"final"`
}

// payload is what a step writes, kept in memory only: a file, or a tree of relative path → bytes.
type payload struct {
	file []byte
	tree map[string][]byte
}

type simulatedCrash struct{}

func (simulatedCrash) Error() string { return "simulated crash" }

// SimulateCrash makes the next multi-file operations stop after steps steps, as a crash would, leaving
// their journal record behind. Negative turns it off. For tests.
func (s *Store) SimulateCrash(afterSteps int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.simulatedCrashAfterSteps = afterSteps
}

// perform runs steps with a journal: the operation either completes or is undone, even across a crash.
// Each step re-checks the files it touches, so an external change stops the operation and the steps
// already applied are undone. An uncoordinated writer that changes a file between that check and the
// step's rename can still be replaced, as with single-file saves.
func (s *Store) perform(steps []journalStep, payloads map[int]payload) error {
	if s.options.JournalDirectory == "" {
		return &Error{Kind: WriteFailed, Path: s.root, Reason: "This collection was opened read-only."}
	}
	record := journalRecord{ID: model.NewID(), Root: s.root, Steps: steps}
	journal := filepath.Join(s.options.JournalDirectory, record.ID.String()+".json")
	data, err := json.Marshal(record)
	if err == nil {
		err = os.MkdirAll(s.options.JournalDirectory, 0o700)
	}
	if err == nil {
		err = writeFile(journal, data, false)
	}
	if err != nil {
		return &Error{Kind: WriteFailed, Path: journal, Reason: err.Error()}
	}

	applied := 0
	for i, step := range steps {
		if s.simulatedCrashAfterSteps == applied {
			return simulatedCrash{}
		}
		if err := s.apply(step, payloads[i]); err != nil {
			s.undo(steps[:applied])
			os.Remove(journal)
			return err
		}
		applied++
	}
	if s.simulatedCrashAfterSteps == applied {
		return simulatedCrash{}
	}
	os.Remove(journal)
	return nil
}

// HasInterruptedOperations reports whether journalDirectory holds a record of an unfinished multi-file
// operation on the collection at dir. Read-only: export refuses such a collection rather than
// recovering it as a side effect.
func HasInterruptedOperations(dir, journalDirectory string) bool {
	root, err := canonicalRoot(dir)
	if err != nil {
		return false
	}
	for _, record := range readRecords(journalDirectory) {
		if record.Root == root {
			return true
		}
	}
	return false
}

type namedRecord struct {
	journalRecord
	path string
}

func readRecords(dir string) []namedRecord {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	var records []namedRecord
	for _, e := range entries {
		if filepath.Ext(e.Name()) != ".json" {
			continue
		}
		path := filepath.Join(dir, e.Name())
		data, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		var record journalRecord
		if json.Unmarshal(data, &record) == nil {
			records = append(records, namedRecord{record, path})
		}
	}
	return records
}

// RecoverInterruptedOperations finishes or undoes operations on this collection that were interrupted
// (for example by a crash), then reloads. Files changed outside Tavo since are left as they are and reported.
func (s *Store) RecoverInterruptedOperations() ([]Issue, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.options.JournalDirectory == "" {
		return nil, nil
	}
	var issues []Issue
	recovered := false
	for _, record := range readRecords(s.options.JournalDirectory) {
		if record.Root != s.root {
			continue
		}
		// Complete except for removing the record: keep the result.
		if len(record.Steps) == 0 || !s.isApplied(record.Steps[len(record.Steps)-1]) {
			issues = append(issues, s.undo(record.Steps)...)
		}
		os.Remove(record.path)
		recovered = true
	}
	if recovered {
		if err := s.reload(); err != nil {
			return issues, err
		}
	}
	return issues, nil
}

func (s *Store) apply(step journalStep, p payload) error {
	switch {
	case step.Reorder != nil:
		r := step.Reorder
		current, err := os.ReadFile(s.abs(r.Path))
		if err != nil {
			return &Error{Kind: Missing, Path: r.Path}
		}
		if FingerprintOf(current) != r.Before.Digest {
			return &Error{Kind: ModifiedExternally, Path: r.Path}
		}
		return s.commit(p.file, r.Path, true)

	case step.Rename != nil:
		r := step.Rename
		checked := r.From
		if r.Checked != "" {
			checked = r.From + "/" + r.Checked
		}
		if fingerprintOfFile(s.abs(checked)) != r.Expected.Digest {
			if s.exists(r.From) {
				return &Error{Kind: ModifiedExternally, Path: checked}
			}
			return &Error{Kind: Missing, Path: r.From}
		}
		return s.rename(r.From, r.To)

	case step.Add != nil:
		return s.commit(p.file, step.Add.Path, false)

	case step.CreateDirectory != nil:
		c := step.CreateDirectory
		staging := s.abs(c.Staging)
		err := func() error {
			if err := os.Mkdir(staging, 0o755); err != nil {
				return err
			}
			for _, rel := range slices.Sorted(maps.Keys(p.tree)) {
				path := filepath.Join(staging, filepath.FromSlash(rel))
				if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
					return err
				}
				if err := writeFile(path, p.tree[rel], false); err != nil {
					return err
				}
			}
			return s.rename(c.Staging, c.Final)
		}()
		if err != nil {
			os.RemoveAll(staging)
			if _, ok := errors.AsType[*Error](err); ok {
				return err
			}
			return &Error{Kind: WriteFailed, Path: c.Final, Reason: err.Error()}
		}
	}
	return nil
}

func (s *Store) rename(from, to string) error {
	if err := renameExclusive(s.abs(from), s.abs(to)); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return &Error{Kind: AlreadyExists, Path: to}
		}
		return &Error{Kind: WriteFailed, Path: to, Reason: err.Error()}
	}
	return nil
}

func (s *Store) exists(rel string) bool {
	_, err := os.Lstat(s.abs(rel))
	return err == nil
}

func (s *Store) isApplied(step journalStep) bool {
	switch {
	case step.Reorder != nil:
		return fingerprintOfFile(s.abs(step.Reorder.Path)) == step.Reorder.After.Digest
	case step.Rename != nil:
		return s.exists(step.Rename.To) && !s.exists(step.Rename.From)
	case step.Add != nil:
		return fingerprintOfFile(s.abs(step.Add.Path)) == step.Add.After.Digest
	case step.CreateDirectory != nil:
		return s.exists(step.CreateDirectory.Final) && !s.exists(step.CreateDirectory.Staging)
	}
	return false
}

// undo undoes applied steps, last first. A step whose files no longer look the way Tavo left them is
// skipped and reported: those files were changed outside Tavo and are preserved.
func (s *Store) undo(steps []journalStep) []Issue {
	var issues []Issue
	report := func(path string) {
		issues = append(issues, Issue{path, "An interrupted operation could not be undone here because the file changed outside Tavo. It was left as it is."})
	}
	for i := len(steps) - 1; i >= 0; i-- {
		step := steps[i]
		switch {
		case step.Reorder != nil:
			r := step.Reorder
			current, err := os.ReadFile(s.abs(r.Path))
			if err != nil {
				if s.exists(r.Path) {
					report(r.Path)
				}
				continue
			}
			fingerprint := FingerprintOf(current)
			if fingerprint == r.Before.Digest {
				continue
			}
			restored, err := settingOrder(r.From, r.Kind, current)
			if fingerprint != r.After.Digest || err != nil || s.commit(restored, r.Path, true) != nil {
				report(r.Path)
			}

		case step.Rename != nil:
			r := step.Rename
			if s.exists(r.From) && !s.exists(r.To) {
				continue
			}
			if !s.exists(r.To) || s.exists(r.From) || s.rename(r.To, r.From) != nil {
				report(r.To)
			}

		case step.Add != nil:
			a := step.Add
			if !s.exists(a.Path) {
				continue
			}
			if fingerprintOfFile(s.abs(a.Path)) != a.After.Digest || os.Remove(s.abs(a.Path)) != nil {
				report(a.Path)
			}

		case step.CreateDirectory != nil:
			// The hidden staging directory has a unique name and is never visible as part of the
			// collection, so it is safe to remove. A completed directory is kept (see isApplied).
			if s.exists(step.CreateDirectory.Staging) {
				os.RemoveAll(s.abs(step.CreateDirectory.Staging))
			}
		}
	}
	return issues
}

// settingOrder returns the file with its order replaced. The number is edited in place, so everything
// else keeps its bytes: a reorder is a one-line Git diff and undoing it restores the exact original. A
// file without exactly one top-level order key is re-encoded canonically instead.
func settingOrder(order int, kind string, data []byte) ([]byte, error) {
	var encoded []byte
	var err error
	switch kind {
	case "request":
		var doc model.RequestDocument
		if doc, _, err = model.ReadRequest(data); err == nil {
			doc.Order = order
			encoded, err = model.MarshalRequest(doc)
		}
	case "folder":
		var m model.FolderManifest
		if m, _, err = model.ReadFolder(data); err == nil {
			m.Order = order
			encoded, err = model.MarshalFolder(m)
		}
	default:
		var doc model.EnvironmentDocument
		if doc, _, err = model.ReadEnvironment(data); err == nil {
			doc.Order = order
			encoded, err = model.MarshalEnvironment(doc)
		}
	}
	if err != nil {
		return nil, err
	}
	start, end, ok := topLevelOrderNumber(data)
	if !ok {
		return encoded, nil
	}
	result := append([]byte(nil), data[:start]...)
	result = append(result, strconv.Itoa(order)...)
	return append(result, data[end:]...), nil
}

// topLevelOrderNumber finds the byte range of the number after the only top-level "order": key.
func topLevelOrderNumber(b []byte) (start, end int, ok bool) {
	depth := 0
	lastKeyStart, lastKeyEnd := -1, -1
	var found [][2]int
	isSpace := func(c byte) bool { return c == ' ' || c == '\t' || c == '\n' || c == '\r' }
	for i := 0; i < len(b); i++ {
		switch c := b[i]; {
		case c == '"':
			keyStart := i + 1
			i++
			for i < len(b) && b[i] != '"' {
				if b[i] == '\\' {
					i++
				}
				i++
			}
			if depth == 1 {
				lastKeyStart, lastKeyEnd = keyStart, min(i, len(b))
			} else {
				lastKeyStart = -1
			}
		case c == '{' || c == '[':
			depth++
			lastKeyStart = -1
		case c == '}' || c == ']':
			depth--
			lastKeyStart = -1
		case c == ':':
			if lastKeyStart >= 0 && string(b[lastKeyStart:lastKeyEnd]) == "order" {
				s := i + 1
				for s < len(b) && isSpace(b[s]) {
					s++
				}
				e := s
				for e < len(b) && (b[e] >= '0' && b[e] <= '9' || b[e] == '-') {
					e++
				}
				// A fraction or exponent ("1e3") is left to the canonical fallback.
				plain := e == len(b) || b[e] != '.' && b[e] != 'e' && b[e] != 'E'
				if e > s && plain {
					found = append(found, [2]int{s, e})
				} else {
					found = append(found, [2]int{0, 0})
				}
			}
			lastKeyStart = -1
		case isSpace(c):
		default:
			lastKeyStart = -1
		}
	}
	if len(found) != 1 || found[0][1] == 0 {
		return 0, 0, false
	}
	return found[0][0], found[0][1], true
}
