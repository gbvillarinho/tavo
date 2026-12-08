package storage

import (
	"io/fs"
	"os"

	"github.com/gbvillarinho/tavo/internal/model"
)

// Writing documents that come from an import: as a new collection, or added to an open one.

// Item is a folder with its children, or a request; exactly one of Folder and Request is set.
type Item struct {
	Folder   *model.FolderManifest  `json:"folder,omitempty"`
	Request  *model.RequestDocument `json:"request,omitempty"`
	Children []Item                 `json:"children,omitempty"`
}

// CollectionFiles are the files of a complete collection by slash-separated path, named by the store's
// rules, ready for PublishNewDirectory.
func CollectionFiles(manifest model.CollectionManifest, items []Item, environments []model.EnvironmentDocument) (map[string][]byte, error) {
	data, err := model.MarshalCollection(manifest.Normalized())
	if err != nil {
		return nil, err
	}
	files := map[string][]byte{ManifestName: data}
	if err := layOut(items, "", files); err != nil {
		return nil, err
	}
	taken := map[string]bool{}
	for _, environment := range environments {
		name := EnvironmentFileName(environment.Name, environment.ID, taken)
		taken[name] = true
		if files[join(EnvironmentsDirectory, name)], err = model.MarshalEnvironment(environment.Normalized()); err != nil {
			return nil, err
		}
	}
	return files, nil
}

func layOut(items []Item, directory string, files map[string][]byte) error {
	taken := map[string]bool{}
	for _, item := range items {
		if folder := item.Folder; folder != nil {
			name := FolderDirectoryName(folder.Name, folder.ID, taken, directory == "")
			taken[name] = true
			path := join(directory, name)
			data, err := model.MarshalFolder(*folder)
			if err != nil {
				return err
			}
			files[join(path, FolderManifestName)] = data
			if err := layOut(item.Children, path, files); err != nil {
				return err
			}
			continue
		}
		document := item.Request.Normalized()
		name := RequestFileName(document.Name, document.ID, taken)
		taken[name] = true
		data, err := model.MarshalRequest(document)
		if err != nil {
			return err
		}
		files[join(directory, name)] = data
	}
	return nil
}

// Addition is what an import adds to an existing collection.
type Addition struct {
	// Parent is the folder the item is added to (nil for the root).
	Parent *model.ID
	// Item is the new folder or request, if the import has any.
	Item         *Item
	Environments []model.EnvironmentDocument
	// Variables replace the collection's variables; nil leaves them as they are. The caller has already
	// had the user decide what to do with values that look like credentials.
	Variables []model.VariableBinding
}

// Import adds an addition as one journaled operation: the new folder (or request) and environment files
// appear together or not at all. Changed collection variables are saved first and restored if the rest
// fails. It returns the id of the folder or request added, if any.
func (s *Store) Import(addition Addition, cancelled func() bool) (*model.ID, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	stop := func() bool { return cancelled != nil && cancelled() }
	if stop() {
		return nil, ErrCancelled
	}
	parentPath, err := s.directoryPath(addition.Parent)
	if err != nil {
		return nil, err
	}
	var steps []journalStep
	payloads := map[int]payload{}
	var added *model.ID
	addFile := func(rel string, data []byte) {
		payloads[len(steps)] = payload{file: data}
		steps = append(steps, journalStep{Add: &addStep{Path: rel, After: digest{FingerprintOf(data)}}})
	}

	switch item := addition.Item; {
	case item == nil:
	case item.Folder != nil:
		folder := *item.Folder
		folder.Order = s.nextOrder(addition.Parent)
		data, err := encodeForWriting(model.MarshalFolder(folder))(folder.Name)
		if err != nil {
			return nil, err
		}
		tree := map[string][]byte{FolderManifestName: data}
		if err := layOut(item.Children, "", tree); err != nil {
			return nil, &Error{Kind: WriteFailed, Path: folder.Name, Reason: err.Error()}
		}
		directory := s.newDirectoryPath(folder.Name, folder.ID, parentPath)
		payloads[len(steps)] = payload{tree: tree}
		steps = append(steps, journalStep{CreateDirectory: &createDirectoryStep{Staging: stagingPath(directory), Final: directory}})
		added = &folder.ID
	default:
		document := item.Request.Normalized()
		document.Order = s.nextOrder(addition.Parent)
		rel := join(parentPath, RequestFileName(document.Name, document.ID, directoryNames(s.abs(parentPath))))
		data, err := encodeForWriting(model.MarshalRequest(document))(rel)
		if err != nil {
			return nil, err
		}
		addFile(rel, data)
		added = &document.ID
	}

	if len(addition.Environments) > 0 {
		directory := s.abs(EnvironmentsDirectory)
		// A linked directory would put the files outside the collection.
		if info, err := os.Lstat(directory); err == nil && info.Mode()&fs.ModeSymlink != 0 {
			return nil, &Error{Kind: ReadOnly, Path: EnvironmentsDirectory, Reason: restrictSymbolicLink.String()}
		}
		if err := os.MkdirAll(directory, 0o755); err != nil {
			return nil, &Error{Kind: WriteFailed, Path: EnvironmentsDirectory, Reason: err.Error()}
		}
		taken := directoryNames(directory)
		order := 0
		for _, e := range s.snapshot.Environments {
			order = max(order, e.Document.Order)
		}
		for _, environment := range addition.Environments {
			order += OrderStep
			environment.Order = order
			name := EnvironmentFileName(environment.Name, environment.ID, taken)
			taken[name] = true
			rel := join(EnvironmentsDirectory, name)
			data, err := encodeForWriting(model.MarshalEnvironment(environment.Normalized()))(rel)
			if err != nil {
				return nil, err
			}
			addFile(rel, data)
		}
	}

	original := s.snapshot.Manifest
	var saved Fingerprint
	if addition.Variables != nil {
		manifest := original
		manifest.Variables = addition.Variables
		if saved, err = s.writeManifest(manifest.Normalized(), ""); err != nil {
			return nil, err
		}
	}
	switch {
	case stop():
		err = ErrCancelled
	case len(steps) > 0:
		err = s.perform(steps, payloads)
	}
	if err != nil {
		if saved != "" {
			// Best effort: the error being returned is the one that matters.
			s.writeManifest(original, saved)
		}
		return nil, err
	}
	return added, s.reload()
}
