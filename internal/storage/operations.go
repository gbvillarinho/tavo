package storage

import (
	"maps"
	"os"
	"path"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Structural operations: folders, duplicates, moves, reordering and deletion. Operations touching more
// than one file run through the journal; deletion moves items to the trash, where they can be recovered.

// CreateFolder creates an empty folder at the end of parent. The directory appears complete or not at all.
func (s *Store) CreateFolder(name string, parent *model.ID) (FolderEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	parentPath, err := s.directoryPath(parent)
	if err != nil {
		return FolderEntry{}, err
	}
	id := model.NewID()
	dir := s.newDirectoryPath(name, id, parentPath)
	data, err := encodeForWriting(model.MarshalFolder(model.FolderManifest{ID: id, Name: name, Order: s.nextOrder(parent), Auth: model.Auth{Type: model.AuthInherit}}))(dir)
	if err != nil {
		return FolderEntry{}, err
	}
	steps := []journalStep{{CreateDirectory: &createDirectoryStep{Staging: stagingPath(dir), Final: dir}}}
	if err := s.perform(steps, map[int]payload{0: {tree: map[string][]byte{FolderManifestName: data}}}); err != nil {
		return FolderEntry{}, err
	}
	return s.reloadedFolder(id)
}

// DuplicateRequest copies a request, with a new id, right after the original.
func (s *Store) DuplicateRequest(id model.ID) (RequestEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	original, ok := s.snapshot.Request(id)
	if !ok {
		return RequestEntry{}, &Error{Kind: UnknownItem}
	}
	if original.Restriction.isUnsupported() {
		return RequestEntry{}, &Error{Kind: ReadOnly, Path: original.RelativePath, Reason: original.Restriction.String()}
	}
	duplicate := original.Document
	duplicate.ID = model.NewID()
	duplicate.Name += " copy"

	var steps []journalStep
	payloads := map[int]payload{}
	order, err := s.placeAfter(id, original.Parent, &steps, payloads)
	if err != nil {
		return RequestEntry{}, err
	}
	duplicate.Order = order
	dir, err := s.directoryPath(original.Parent)
	if err != nil {
		return RequestEntry{}, err
	}
	rel := join(dir, RequestFileName(duplicate.Name, duplicate.ID, directoryNames(s.abs(dir))))
	data, err := encodeForWriting(model.MarshalRequest(duplicate))(rel)
	if err != nil {
		return RequestEntry{}, err
	}
	payloads[len(steps)] = payload{file: data}
	steps = append(steps, journalStep{Add: &addStep{Path: rel, After: digest{FingerprintOf(data)}}})
	if err := s.perform(steps, payloads); err != nil {
		return RequestEntry{}, err
	}
	if err := s.reload(); err != nil {
		return RequestEntry{}, err
	}
	entry, ok := s.snapshot.Request(duplicate.ID)
	if !ok {
		return RequestEntry{}, &Error{Kind: UnknownItem}
	}
	return entry, nil
}

// DuplicateFolder copies a folder and everything in it, with new ids, right after the original.
func (s *Store) DuplicateFolder(id model.ID) (FolderEntry, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	original, ok := s.snapshot.Folder(id)
	if !ok {
		return FolderEntry{}, &Error{Kind: UnknownFolder}
	}
	nested := s.snapshot.FolderAndDescendants(id)
	var folders []FolderEntry
	var requests []RequestEntry
	for _, f := range s.snapshot.Folders {
		if nested[f.ID()] {
			folders = append(folders, f)
		}
	}
	for _, r := range s.snapshot.Requests {
		if r.Parent != nil && nested[*r.Parent] {
			requests = append(requests, r)
		}
	}
	for _, f := range folders {
		if f.Restriction.isUnsupported() {
			return FolderEntry{}, &Error{Kind: ReadOnly, Path: f.RelativePath, Reason: f.Restriction.String()}
		}
	}
	for _, r := range requests {
		if r.Restriction.isUnsupported() {
			return FolderEntry{}, &Error{Kind: ReadOnly, Path: r.RelativePath, Reason: r.Restriction.String()}
		}
	}

	source := original.DirectoryPath()
	relative := func(p string) string { return p[len(source)+1:] }
	tree := map[string][]byte{}
	var top model.FolderManifest
	for _, f := range folders {
		manifest := f.Manifest
		manifest.ID = model.NewID()
		if f.ID() == id {
			manifest.Name += " copy"
			top = manifest
			continue // written below, once its order is known
		}
		data, err := encodeForWriting(model.MarshalFolder(manifest))(f.RelativePath)
		if err != nil {
			return FolderEntry{}, err
		}
		tree[relative(f.RelativePath)] = data
	}
	for _, r := range requests {
		doc := r.Document
		doc.ID = model.NewID()
		data, err := encodeForWriting(model.MarshalRequest(doc))(r.RelativePath)
		if err != nil {
			return FolderEntry{}, err
		}
		tree[relative(r.RelativePath)] = data
	}

	var steps []journalStep
	payloads := map[int]payload{}
	order, err := s.placeAfter(id, original.Parent, &steps, payloads)
	if err != nil {
		return FolderEntry{}, err
	}
	top.Order = order
	data, err := encodeForWriting(model.MarshalFolder(top))(original.RelativePath)
	if err != nil {
		return FolderEntry{}, err
	}
	tree[FolderManifestName] = data

	dir := s.newDirectoryPath(top.Name, top.ID, parentDirectory(source))
	payloads[len(steps)] = payload{tree: tree}
	steps = append(steps, journalStep{CreateDirectory: &createDirectoryStep{Staging: stagingPath(dir), Final: dir}})
	if err := s.perform(steps, payloads); err != nil {
		return FolderEntry{}, err
	}
	return s.reloadedFolder(top.ID)
}

// Move moves a request or folder to position index among the children of parent (nil for the root).
// index counts the destination's children without the item being moved.
func (s *Store) Move(id model.ID, parent *model.ID, index int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var (
		rel, kind     string
		currentParent *model.ID
		restriction   *Restriction
		fingerprint   Fingerprint
		currentOrder  int
		request       *RequestEntry
		folder        *FolderEntry
	)
	if r, ok := s.snapshot.Request(id); ok {
		request = &r
		rel, kind, currentParent, restriction, fingerprint, currentOrder = r.RelativePath, "request", r.Parent, r.Restriction, r.Fingerprint, r.Document.Order
	} else if f, ok := s.snapshot.Folder(id); ok {
		folder = &f
		if parent != nil && s.snapshot.FolderAndDescendants(id)[*parent] {
			return &Error{Kind: InvalidMove, Reason: "A folder can't be moved into itself."}
		}
		rel, kind, currentParent, restriction, fingerprint, currentOrder = f.RelativePath, "folder", f.Parent, f.Restriction, f.Fingerprint, f.Manifest.Order
	} else {
		return &Error{Kind: UnknownItem}
	}
	if restriction != nil {
		return &Error{Kind: ReadOnly, Path: rel, Reason: restriction.String()}
	}
	target, err := s.directoryPath(parent)
	if err != nil {
		return err
	}

	var steps []journalStep
	payloads := map[int]payload{}
	var siblings []Node
	for _, n := range s.snapshot.Children(parent) {
		if n.ID() != id {
			siblings = append(siblings, n)
		}
	}
	order, err := s.place(index, siblings, &steps, payloads)
	if err != nil {
		return err
	}

	manifestPath := rel
	if !sameParent(parent, currentParent) {
		// A request moves as its file; a folder as its directory, checked through its folder.json.
		var from, checked, name string
		if request != nil {
			from = request.RelativePath
			name = RequestFileName(request.Document.Name, request.ID(), directoryNames(s.abs(target)))
		} else {
			from, checked = folder.DirectoryPath(), FolderManifestName
			name = path.Base(s.newDirectoryPath(folder.Manifest.Name, folder.ID(), target))
		}
		to := join(target, name)
		steps = append(steps, journalStep{Rename: &renameStep{From: from, To: to, Checked: checked, Expected: digest{fingerprint}}})
		manifestPath = to
		if checked != "" {
			manifestPath = to + "/" + checked
		}
	}
	if order != currentOrder {
		current, err := s.currentBytes(rel, fingerprint)
		if err != nil {
			return err
		}
		data, err := settingOrder(order, kind, current)
		if err != nil {
			return &Error{Kind: WriteFailed, Path: rel, Reason: err.Error()}
		}
		payloads[len(steps)] = payload{file: data}
		steps = append(steps, journalStep{Reorder: &reorderStep{Path: manifestPath, Kind: kind, From: currentOrder, Before: digest{fingerprint}, After: digest{FingerprintOf(data)}}})
	}
	if len(steps) == 0 {
		return nil
	}
	if err := s.perform(steps, payloads); err != nil {
		return err
	}
	return s.reload()
}

// MoveEnvironment moves an environment to position index in the environment list.
func (s *Store) MoveEnvironment(id model.ID, index int) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry, ok := s.snapshot.Environment(id)
	if !ok {
		return &Error{Kind: UnknownItem}
	}
	if entry.Restriction != nil {
		return &Error{Kind: ReadOnly, Path: entry.RelativePath, Reason: entry.Restriction.String()}
	}
	var others []EnvironmentEntry
	var orders []int
	for _, e := range s.snapshot.Environments {
		if e.ID() != id {
			others = append(others, e)
			orders = append(orders, e.Document.Order)
		}
	}
	var steps []journalStep
	payloads := map[int]payload{}
	order, renumbered := placement(index, orders)
	for _, position := range slices.Sorted(maps.Keys(renumbered)) {
		o := others[position]
		if err := s.appendReorder(o.RelativePath, "environment", o.Document.Order, renumbered[position], o.Fingerprint, o.Restriction, &steps, payloads); err != nil {
			return err
		}
	}
	if err := s.appendReorder(entry.RelativePath, "environment", entry.Document.Order, order, entry.Fingerprint, nil, &steps, payloads); err != nil {
		return err
	}
	if len(steps) == 0 {
		return nil
	}
	if err := s.perform(steps, payloads); err != nil {
		return err
	}
	return s.reload()
}

// Trash moves a request or folder to the trash, unless its file changed outside Tavo.
func (s *Store) Trash(id model.ID) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if r, ok := s.snapshot.Request(id); ok {
		return s.moveToTrash(r.RelativePath, r.RelativePath, r.Fingerprint)
	}
	if f, ok := s.snapshot.Folder(id); ok {
		return s.moveToTrash(f.DirectoryPath(), f.RelativePath, f.Fingerprint)
	}
	return &Error{Kind: UnknownItem}
}

// TrashEnvironment moves an environment file to the trash. Its secret values are kept, so restoring the
// file from the trash restores the environment completely. basedOn "" means the last version read.
func (s *Store) TrashEnvironment(id model.ID, basedOn Fingerprint) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	entry, ok := s.snapshot.Environment(id)
	if !ok {
		return &Error{Kind: UnknownItem}
	}
	if basedOn == "" {
		basedOn = entry.Fingerprint
	}
	return s.moveToTrash(entry.RelativePath, entry.RelativePath, basedOn)
}

func (s *Store) moveToTrash(rel, checked string, expected Fingerprint) error {
	current := fingerprintOfFile(s.abs(checked))
	if current == "" {
		return &Error{Kind: Missing, Path: checked}
	}
	if current != expected {
		return &Error{Kind: ModifiedExternally, Path: checked}
	}
	if s.options.Trash == nil {
		return &Error{Kind: WriteFailed, Path: checked, Reason: "Moving to the trash is not available here."}
	}
	if err := s.options.Trash(s.abs(rel)); err != nil {
		return &Error{Kind: WriteFailed, Path: checked, Reason: err.Error()}
	}
	return s.reload()
}

// placement returns the order for an item inserted at index among siblings with ascending orders, and
// the siblings (by position) that must be renumbered first because no gap is left.
func placement(index int, orders []int) (int, map[int]int) {
	index = max(0, min(index, len(orders)))
	hasPrevious, hasNext := index > 0, index < len(orders)
	switch {
	case !hasPrevious && !hasNext:
		return OrderStep, nil
	case hasPrevious && !hasNext:
		return orders[index-1] + OrderStep, nil
	case !hasPrevious && hasNext:
		return orders[index] - OrderStep, nil
	case orders[index]-orders[index-1] >= 2:
		previous := orders[index-1]
		return previous + (orders[index]-previous)/2, nil
	}
	renumbered := map[int]int{}
	for position, order := range orders {
		updated := (position + 2) * OrderStep
		if position < index {
			updated = (position + 1) * OrderStep
		}
		if updated != order {
			renumbered[position] = updated
		}
	}
	return (index + 1) * OrderStep, renumbered
}

func (s *Store) place(index int, siblings []Node, steps *[]journalStep, payloads map[int]payload) (int, error) {
	orders := make([]int, len(siblings))
	for i, n := range siblings {
		orders[i] = n.order()
	}
	order, renumbered := placement(index, orders)
	for _, position := range slices.Sorted(maps.Keys(renumbered)) {
		n := siblings[position]
		var err error
		if n.Request != nil {
			err = s.appendReorder(n.Request.RelativePath, "request", n.Request.Document.Order, renumbered[position], n.Request.Fingerprint, n.Request.Restriction, steps, payloads)
		} else {
			err = s.appendReorder(n.Folder.RelativePath, "folder", n.Folder.Manifest.Order, renumbered[position], n.Folder.Fingerprint, n.Folder.Restriction, steps, payloads)
		}
		if err != nil {
			return 0, err
		}
	}
	return order, nil
}

func (s *Store) placeAfter(id model.ID, parent *model.ID, steps *[]journalStep, payloads map[int]payload) (int, error) {
	siblings := s.snapshot.Children(parent)
	index := len(siblings)
	for i, n := range siblings {
		if n.ID() == id {
			index = i + 1
			break
		}
	}
	return s.place(index, siblings, steps, payloads)
}

func (s *Store) appendReorder(rel, kind string, from, to int, fingerprint Fingerprint, restriction *Restriction, steps *[]journalStep, payloads map[int]payload) error {
	if from == to {
		return nil
	}
	if restriction != nil {
		return &Error{Kind: ReadOnly, Path: rel, Reason: restriction.String()}
	}
	current, err := s.currentBytes(rel, fingerprint)
	if err != nil {
		return err
	}
	data, err := settingOrder(to, kind, current)
	if err != nil {
		return &Error{Kind: WriteFailed, Path: rel, Reason: err.Error()}
	}
	payloads[len(*steps)] = payload{file: data}
	*steps = append(*steps, journalStep{Reorder: &reorderStep{Path: rel, Kind: kind, From: from, Before: digest{fingerprint}, After: digest{FingerprintOf(data)}}})
	return nil
}

// currentBytes returns the file's bytes, provided it still matches the fingerprint the operation is based on.
func (s *Store) currentBytes(rel string, expected Fingerprint) ([]byte, error) {
	data, err := os.ReadFile(s.abs(rel))
	if err != nil {
		return nil, &Error{Kind: Missing, Path: rel}
	}
	if FingerprintOf(data) != expected {
		return nil, &Error{Kind: ModifiedExternally, Path: rel}
	}
	return data, nil
}

func (s *Store) newDirectoryPath(name string, id model.ID, parent string) string {
	return join(parent, FolderDirectoryName(name, id, directoryNames(s.abs(parent)), parent == ""))
}

func (s *Store) reloadedFolder(id model.ID) (FolderEntry, error) {
	if err := s.reload(); err != nil {
		return FolderEntry{}, err
	}
	entry, ok := s.snapshot.Folder(id)
	if !ok {
		return FolderEntry{}, &Error{Kind: UnknownFolder}
	}
	return entry, nil
}

func stagingPath(dir string) string {
	return join(parentDirectory(dir), "."+path.Base(dir)+"."+model.NewID().String()+".tavo-staging")
}

// parentDirectory is the slash-separated parent of rel, "" at the root.
func parentDirectory(rel string) string {
	if i := strings.LastIndex(rel, "/"); i >= 0 {
		return rel[:i]
	}
	return ""
}
