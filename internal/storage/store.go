// Package storage owns collection directories on disk: loading them, saving single files with
// fingerprint checks, multi-file operations through a journal with crash recovery, and this computer's
// private local state.
package storage

import (
	"cmp"
	"errors"
	"io/fs"
	"maps"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Restriction says why an entry is loaded but must not be written (and, for unsupported content, not sent).
type Restriction struct {
	Kind string `json:"kind"` // "symbolicLink", "duplicateID" or "unsupportedContent"
	// Keys are the key paths this version does not understand, for "unsupportedContent".
	Keys []string `json:"keys,omitempty"`
}

var (
	restrictSymbolicLink = &Restriction{Kind: "symbolicLink"}
	restrictDuplicateID  = &Restriction{Kind: "duplicateID"}
)

func unsupported(keys []string) *Restriction {
	if len(keys) == 0 {
		return nil
	}
	return &Restriction{Kind: "unsupportedContent", Keys: keys}
}

func (r *Restriction) String() string {
	switch r.Kind {
	case "symbolicLink":
		return "it is a symbolic link, which Tavo does not write through."
	case "duplicateID":
		return "another file in the collection has the same id."
	default:
		return "it contains content this version of Tavo does not understand (" + strings.Join(r.Keys, ", ") + ")."
	}
}

func (r *Restriction) isUnsupported() bool { return r != nil && r.Kind == "unsupportedContent" }

// Issue is a file that was skipped or is restricted, with the reason.
type Issue struct {
	Path    string `json:"path"`
	Message string `json:"message"`
}

type FolderEntry struct {
	Manifest model.FolderManifest `json:"manifest"`
	Parent   *model.ID            `json:"parent"`
	// RelativePath is the path of its folder.json.
	RelativePath string       `json:"relativePath"`
	Restriction  *Restriction `json:"restriction"`
	Fingerprint  Fingerprint  `json:"fingerprint"`
}

func (f FolderEntry) ID() model.ID { return f.Manifest.ID }

// DirectoryPath is the path of the folder's directory.
func (f FolderEntry) DirectoryPath() string { return path.Dir(f.RelativePath) }

type RequestEntry struct {
	Document     model.RequestDocument `json:"document"`
	Parent       *model.ID             `json:"parent"`
	RelativePath string                `json:"relativePath"`
	Restriction  *Restriction          `json:"restriction"`
	Fingerprint  Fingerprint           `json:"fingerprint"`
}

func (r RequestEntry) ID() model.ID { return r.Document.ID }

// CanSend is false for content this version doesn't understand: sending ignores nothing.
func (r RequestEntry) CanSend() bool { return !r.Restriction.isUnsupported() }

type EnvironmentEntry struct {
	Document     model.EnvironmentDocument `json:"document"`
	RelativePath string                    `json:"relativePath"`
	Restriction  *Restriction              `json:"restriction"`
	Fingerprint  Fingerprint               `json:"fingerprint"`
}

func (e EnvironmentEntry) ID() model.ID { return e.Document.ID }

// Node is a folder or a request in the tree; exactly one is set.
type Node struct {
	Folder  *FolderEntry
	Request *RequestEntry
}

func (n Node) ID() model.ID {
	if n.Folder != nil {
		return n.Folder.ID()
	}
	return n.Request.ID()
}

func (n Node) order() int {
	if n.Folder != nil {
		return n.Folder.Manifest.Order
	}
	return n.Request.Document.Order
}

func (n Node) name() string {
	if n.Folder != nil {
		return n.Folder.Manifest.Name
	}
	return n.Request.Document.Name
}

func compareNodes(a, b Node) int {
	return cmp.Or(cmp.Compare(a.order(), b.order()),
		strings.Compare(strings.ToLower(a.name()), strings.ToLower(b.name())),
		strings.Compare(a.ID().String(), b.ID().String()))
}

func compareEnvironments(a, b EnvironmentEntry) int {
	return cmp.Or(cmp.Compare(a.Document.Order, b.Document.Order),
		strings.Compare(strings.ToLower(a.Document.Name), strings.ToLower(b.Document.Name)),
		strings.Compare(a.ID().String(), b.ID().String()))
}

// Snapshot is an immutable view of a collection as last read or written by its store.
type Snapshot struct {
	Root                string                   `json:"root"`
	Manifest            model.CollectionManifest `json:"manifest"`
	ManifestRestriction *Restriction             `json:"manifestRestriction"`
	ManifestFingerprint Fingerprint              `json:"manifestFingerprint"`
	Folders             []FolderEntry            `json:"folders"`
	Requests            []RequestEntry           `json:"requests"`
	// Environments are in display order.
	Environments []EnvironmentEntry `json:"environments"`
	Issues       []Issue            `json:"issues"`
}

// Children lists the folders and requests directly inside folder (nil for the root), in display order.
func (s Snapshot) Children(folder *model.ID) []Node {
	var nodes []Node
	for i := range s.Folders {
		if sameParent(s.Folders[i].Parent, folder) {
			nodes = append(nodes, Node{Folder: &s.Folders[i]})
		}
	}
	for i := range s.Requests {
		if sameParent(s.Requests[i].Parent, folder) {
			nodes = append(nodes, Node{Request: &s.Requests[i]})
		}
	}
	slices.SortStableFunc(nodes, compareNodes)
	return nodes
}

func sameParent(a, b *model.ID) bool { return a == nil && b == nil || a != nil && b != nil && *a == *b }

func (s Snapshot) Request(id model.ID) (RequestEntry, bool) {
	for _, r := range s.Requests {
		if r.ID() == id {
			return r, true
		}
	}
	return RequestEntry{}, false
}

func (s Snapshot) Folder(id model.ID) (FolderEntry, bool) {
	for _, f := range s.Folders {
		if f.ID() == id {
			return f, true
		}
	}
	return FolderEntry{}, false
}

func (s Snapshot) Environment(id model.ID) (EnvironmentEntry, bool) {
	for _, e := range s.Environments {
		if e.ID() == id {
			return e, true
		}
	}
	return EnvironmentEntry{}, false
}

// FolderAndDescendants is folder itself and every folder nested in it.
func (s Snapshot) FolderAndDescendants(folder model.ID) map[model.ID]bool {
	result := map[model.ID]bool{folder: true}
	frontier := []model.ID{folder}
	for len(frontier) > 0 {
		next := frontier[len(frontier)-1]
		frontier = frontier[:len(frontier)-1]
		for _, child := range s.Folders {
			if child.Parent != nil && *child.Parent == next && !result[child.ID()] {
				result[child.ID()] = true
				frontier = append(frontier, child.ID())
			}
		}
	}
	return result
}

func (s Snapshot) clone() Snapshot {
	s.Folders = slices.Clone(s.Folders)
	s.Requests = slices.Clone(s.Requests)
	s.Environments = slices.Clone(s.Environments)
	s.Issues = slices.Clone(s.Issues)
	return s
}

// Options configure a Store.
type Options struct {
	// JournalDirectory is where multi-file operations record their intent. Empty for read-only users
	// such as the CLI: they can't run multi-file operations or recover.
	JournalDirectory string
	// Trash moves a file or directory to the system trash. Required for Trash and TrashEnvironment.
	Trash func(path string) error
}

// Store owns one collection directory: it loads it and serializes every write to it.
//
// Every write compares the file on disk with the fingerprint of the version the caller edited (by
// default the one this store last read or wrote) and refuses when they differ, then replaces it
// atomically. That narrows, but cannot close, the window in which another program writing at the same
// moment would have its change replaced.
type Store struct {
	root    string
	options Options

	mu       sync.Mutex
	snapshot Snapshot
	// fingerprints of each file as last read or written, keyed by relative path.
	fingerprints map[string]Fingerprint
	// simulatedCrashAfterSteps stops multi-file operations after this many steps, as a crash would
	// (tests only; negative means never).
	simulatedCrashAfterSteps int
}

// Open opens an existing collection directory. Unreadable files are reported in Issues; the rest loads.
func Open(dir string, options Options) (*Store, error) {
	root, err := canonicalRoot(dir)
	if err != nil {
		return nil, &Error{Kind: NotACollection, Path: dir}
	}
	l := loader{root: root, fingerprints: map[string]Fingerprint{}}
	snapshot, err := l.load()
	if err != nil {
		return nil, err
	}
	return &Store{root: root, options: options, snapshot: snapshot, fingerprints: l.fingerprints, simulatedCrashAfterSteps: -1}, nil
}

// ReadSnapshot reads a collection without opening a store: no journal, no recovery, nothing written.
// It returns the snapshot and the fingerprint of every file it loaded, keyed by relative path.
func ReadSnapshot(dir string) (Snapshot, map[string]Fingerprint, error) {
	root, err := canonicalRoot(dir)
	if err != nil {
		return Snapshot{}, nil, &Error{Kind: NotACollection, Path: dir}
	}
	l := loader{root: root, fingerprints: map[string]Fingerprint{}}
	snapshot, err := l.load()
	return snapshot, l.fingerprints, err
}

// Create creates a collection at dir, which must not exist yet. The directory appears complete or not at all.
func Create(dir, name string, id model.ID, options Options) (*Store, error) {
	data, err := model.MarshalCollection(model.CollectionManifest{ID: id, Name: name, Auth: model.Auth{Type: model.AuthNone}})
	if err != nil {
		return nil, err
	}
	if err := PublishNewDirectory(dir, map[string][]byte{ManifestName: data}, nil); err != nil {
		return nil, err
	}
	return Open(dir, options)
}

func canonicalRoot(dir string) (string, error) {
	abs, err := filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	return filepath.EvalSymlinks(abs)
}

// Root is the collection's directory, absolute with its symlinks resolved.
func (s *Store) Root() string { return s.root }

// Snapshot returns the collection as last read or written.
func (s *Store) Snapshot() Snapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.snapshot.clone()
}

// Fingerprints returns the fingerprint of every file as last read or written, keyed by relative path.
func (s *Store) Fingerprints() map[string]Fingerprint {
	s.mu.Lock()
	defer s.mu.Unlock()
	return maps.Clone(s.fingerprints)
}

// Reload reads the directory again, after external changes. Files whose bytes still match what this
// store last read or wrote (including its own writes) produce identical entries.
func (s *Store) Reload() (Snapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.reload(); err != nil {
		return Snapshot{}, err
	}
	return s.snapshot.clone(), nil
}

func (s *Store) reload() error {
	l := loader{root: s.root, fingerprints: map[string]Fingerprint{}}
	snapshot, err := l.load()
	if err != nil {
		return err
	}
	s.snapshot, s.fingerprints = snapshot, l.fingerprints
	return nil
}

// SaveOptions qualify a single-file save.
type SaveOptions struct {
	// In is the folder a new request is added to (nil for the root).
	In *model.ID
	// BasedOn is the fingerprint of the version the caller edited; the save is refused if the file no
	// longer has it. Empty means the version this store last read or wrote.
	BasedOn Fingerprint
	// AllowSensitiveValues writes values that look like credentials instead of refusing them.
	AllowSensitiveValues bool
}

// SaveRequest saves a request. An existing request is replaced in place, keeping its order; a new one is
// added to options.In after its siblings.
func (s *Store) SaveRequest(doc model.RequestDocument, options SaveOptions) (RequestEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	doc = doc.Normalized()
	if !options.AllowSensitiveValues {
		if names := doc.HTTP.SensitiveFieldNames(); len(names) > 0 {
			return RequestEntry{}, &Error{Kind: ContainsSensitiveValues, Names: names}
		}
	}
	for i, entry := range s.snapshot.Requests {
		if entry.ID() != doc.ID {
			continue
		}
		doc.Order = entry.Document.Order
		data, err := encodeForWriting(model.MarshalRequest(doc))(entry.RelativePath)
		if err != nil {
			return RequestEntry{}, err
		}
		if entry.Fingerprint, err = s.replaceFile(entry.RelativePath, data, entry.Restriction, options.BasedOn); err != nil {
			return RequestEntry{}, err
		}
		entry.Document = doc
		s.snapshot.Requests[i] = entry
		return entry, nil
	}
	return s.add(doc, options.In)
}

// SaveManifest saves collection.json (name and collection variables).
func (s *Store) SaveManifest(manifest model.CollectionManifest, options SaveOptions) (Fingerprint, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	manifest = manifest.Normalized()
	if !options.AllowSensitiveValues {
		if names := model.SensitiveNames(manifest.Variables, s.snapshot.Manifest.Variables); len(names) > 0 {
			return "", &Error{Kind: ContainsSensitiveValues, Names: names}
		}
	}
	return s.writeManifest(manifest, options.BasedOn)
}

func (s *Store) writeManifest(manifest model.CollectionManifest, basedOn Fingerprint) (Fingerprint, error) {
	data, err := encodeForWriting(model.MarshalCollection(manifest))(ManifestName)
	if err != nil {
		return "", err
	}
	fingerprint, err := s.replaceFile(ManifestName, data, s.snapshot.ManifestRestriction, basedOn)
	if err != nil {
		return "", err
	}
	s.snapshot.ManifestFingerprint, s.snapshot.Manifest = fingerprint, manifest
	return fingerprint, nil
}

// SaveEnvironment saves an environment, creating environments/<name>.env.json for a new one (placed last).
func (s *Store) SaveEnvironment(doc model.EnvironmentDocument, options SaveOptions) (EnvironmentEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	doc = doc.Normalized()
	existing, found := s.snapshot.Environment(doc.ID)
	if !options.AllowSensitiveValues {
		if names := model.SensitiveNames(doc.Variables, existing.Document.Variables); len(names) > 0 {
			return EnvironmentEntry{}, &Error{Kind: ContainsSensitiveValues, Names: names}
		}
	}
	if found {
		for i := range s.snapshot.Environments {
			if s.snapshot.Environments[i].ID() != doc.ID {
				continue
			}
			entry := s.snapshot.Environments[i]
			doc.Order = entry.Document.Order
			data, err := encodeForWriting(model.MarshalEnvironment(doc))(entry.RelativePath)
			if err != nil {
				return EnvironmentEntry{}, err
			}
			if entry.Fingerprint, err = s.replaceFile(entry.RelativePath, data, entry.Restriction, options.BasedOn); err != nil {
				return EnvironmentEntry{}, err
			}
			entry.Document = doc
			s.snapshot.Environments[i] = entry
			return entry, nil
		}
	}

	highest := 0
	for _, e := range s.snapshot.Environments {
		highest = max(highest, e.Document.Order)
	}
	doc.Order = highest + OrderStep
	dir := filepath.Join(s.root, EnvironmentsDirectory)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return EnvironmentEntry{}, &Error{Kind: WriteFailed, Path: EnvironmentsDirectory, Reason: err.Error()}
	}
	rel := EnvironmentsDirectory + "/" + EnvironmentFileName(doc.Name, doc.ID, directoryNames(dir))
	data, err := encodeForWriting(model.MarshalEnvironment(doc))(rel)
	if err != nil {
		return EnvironmentEntry{}, err
	}
	if err := s.commit(data, rel, false); err != nil {
		return EnvironmentEntry{}, err
	}
	entry := EnvironmentEntry{Document: doc, RelativePath: rel, Fingerprint: FingerprintOf(data)}
	s.snapshot.Environments = append(s.snapshot.Environments, entry)
	slices.SortStableFunc(s.snapshot.Environments, compareEnvironments)
	return entry, nil
}

// RenameFolder renames a folder (its folder.json; the directory name is cosmetic and kept).
func (s *Store) RenameFolder(id model.ID, name string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i, entry := range s.snapshot.Folders {
		if entry.ID() != id {
			continue
		}
		manifest := entry.Manifest
		manifest.Name = name
		data, err := encodeForWriting(model.MarshalFolder(manifest))(entry.RelativePath)
		if err != nil {
			return err
		}
		if entry.Fingerprint, err = s.replaceFile(entry.RelativePath, data, entry.Restriction, ""); err != nil {
			return err
		}
		entry.Manifest = manifest
		s.snapshot.Folders[i] = entry
		return nil
	}
	return &Error{Kind: UnknownFolder}
}

func (s *Store) add(doc model.RequestDocument, folder *model.ID) (RequestEntry, error) {
	dirPath, err := s.directoryPath(folder)
	if err != nil {
		return RequestEntry{}, err
	}
	doc.Order = s.nextOrder(folder)
	name := RequestFileName(doc.Name, doc.ID, directoryNames(s.abs(dirPath)))
	rel := join(dirPath, name)
	data, err := encodeForWriting(model.MarshalRequest(doc))(rel)
	if err != nil {
		return RequestEntry{}, err
	}
	if err := s.commit(data, rel, false); err != nil {
		return RequestEntry{}, err
	}
	entry := RequestEntry{Document: doc, Parent: folder, RelativePath: rel, Fingerprint: FingerprintOf(data)}
	s.snapshot.Requests = append(s.snapshot.Requests, entry)
	return entry, nil
}

// directoryPath is the directory of folder relative to the root ("" for the root). The folder must be writable.
func (s *Store) directoryPath(folder *model.ID) (string, error) {
	if folder == nil {
		return "", nil
	}
	entry, ok := s.snapshot.Folder(*folder)
	if !ok {
		return "", &Error{Kind: UnknownFolder}
	}
	if entry.Restriction != nil {
		return "", &Error{Kind: ReadOnly, Path: entry.RelativePath, Reason: entry.Restriction.String()}
	}
	return entry.DirectoryPath(), nil
}

func (s *Store) nextOrder(parent *model.ID) int {
	highest := 0
	for _, n := range s.snapshot.Children(parent) {
		highest = max(highest, n.order())
	}
	return highest + OrderStep
}

// replaceFile replaces one file after checking it still has the expected fingerprint.
func (s *Store) replaceFile(rel string, data []byte, restriction *Restriction, basedOn Fingerprint) (Fingerprint, error) {
	if restriction != nil {
		return "", &Error{Kind: ReadOnly, Path: rel, Reason: restriction.String()}
	}
	current, err := os.ReadFile(s.abs(rel))
	if err != nil {
		return "", &Error{Kind: Missing, Path: rel}
	}
	if basedOn == "" {
		basedOn = s.fingerprints[rel]
	}
	if FingerprintOf(current) != basedOn {
		return "", &Error{Kind: ModifiedExternally, Path: rel}
	}
	if string(data) != string(current) {
		if err := s.commit(data, rel, true); err != nil {
			return "", err
		}
	} else {
		s.fingerprints[rel] = FingerprintOf(data)
	}
	return FingerprintOf(data), nil
}

func (s *Store) commit(data []byte, rel string, replacing bool) error {
	path := s.abs(rel)
	if err := writeFile(path, data, replacing); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return &Error{Kind: AlreadyExists, Path: rel}
		}
		return &Error{Kind: WriteFailed, Path: rel, Reason: err.Error()}
	}
	// Read back: if another writer replaced the file right after our rename, report it rather than claim success.
	if written, err := os.ReadFile(path); err != nil || string(written) != string(data) {
		delete(s.fingerprints, rel)
		return &Error{Kind: ModifiedExternally, Path: rel}
	}
	s.fingerprints[rel] = FingerprintOf(data)
	return nil
}

func (s *Store) abs(rel string) string {
	if rel == "" {
		return s.root
	}
	return filepath.Join(s.root, filepath.FromSlash(rel))
}

func encodeForWriting(data []byte, err error) func(rel string) ([]byte, error) {
	return func(rel string) ([]byte, error) {
		if err != nil {
			return nil, &Error{Kind: WriteFailed, Path: rel, Reason: err.Error()}
		}
		return data, nil
	}
}

// directoryNames lists the entries of dir (empty if it can't be read).
func directoryNames(dir string) map[string]bool {
	names := map[string]bool{}
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		names[e.Name()] = true
	}
	return names
}

// join joins slash-separated relative paths, treating "" as the root.
func join(dir, name string) string {
	if dir == "" {
		return name
	}
	return dir + "/" + name
}
