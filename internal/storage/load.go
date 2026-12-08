package storage

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// loader walks a collection directory once and builds its snapshot.
type loader struct {
	root         string
	fingerprints map[string]Fingerprint
	folders      []FolderEntry
	requests     []RequestEntry
	environments []EnvironmentEntry
	issues       []Issue
}

func (l *loader) load() (Snapshot, error) {
	manifestPath := filepath.Join(l.root, ManifestName)
	data, err := os.ReadFile(manifestPath)
	if err != nil {
		return Snapshot{}, &Error{Kind: NotACollection, Path: l.root}
	}
	manifest, unknown, err := model.ReadCollection(data)
	if newer, ok := errors.AsType[*model.NewerSchemaError](err); ok {
		return Snapshot{}, &Error{Kind: NewerSchema, Path: manifestPath, Version: newer.Version}
	}
	if err != nil {
		return Snapshot{}, &Error{Kind: InvalidFile, Path: manifestPath, Reason: err.Error()}
	}
	l.fingerprints[ManifestName] = FingerprintOf(data)

	if err := l.walk(l.root, "", nil); err != nil {
		return Snapshot{}, err
	}
	l.loadEnvironments()
	l.markDuplicates()

	slices.SortStableFunc(l.environments, compareEnvironments)
	slices.SortStableFunc(l.issues, func(a, b Issue) int { return strings.Compare(a.Path, b.Path) })
	return Snapshot{
		Root:                l.root,
		Manifest:            manifest,
		ManifestRestriction: unsupported(unknown),
		ManifestFingerprint: FingerprintOf(data),
		Folders:             l.folders,
		Requests:            l.requests,
		Environments:        l.environments,
		Issues:              l.issues,
	}, nil
}

func (l *loader) issue(path, message string) { l.issues = append(l.issues, Issue{path, message}) }

// insideRoot reports whether a link's target resolves inside the collection.
func (l *loader) insideRoot(link string) (string, bool) {
	target, err := filepath.EvalSymlinks(link)
	if err != nil {
		return "", false
	}
	return target, strings.HasPrefix(target, l.root+string(filepath.Separator))
}

func (l *loader) walk(dir, rel string, parent *model.ID) error {
	entries, err := os.ReadDir(dir) // sorted by name
	if err != nil {
		return &Error{Kind: InvalidFile, Path: dir, Reason: err.Error()}
	}
	for _, entry := range entries {
		name := entry.Name()
		path := join(rel, name)
		abs := filepath.Join(dir, name)
		// Hidden entries, including temp files left by an interrupted save, are not part of the
		// collection. Opening is read-only: nothing here is deleted, since a matching name doesn't
		// prove Tavo made it.
		if strings.HasPrefix(name, ".") {
			continue
		}
		// Environments live here; a folder can't use the name.
		if rel == "" && strings.ToLower(name) == EnvironmentsDirectory {
			if _, err := os.Stat(filepath.Join(abs, FolderManifestName)); err == nil {
				l.issue(path, "“environments” is reserved for environment files, so this folder was not loaded. Rename the directory to load it.")
			}
			continue
		}

		switch {
		case entry.Type()&fs.ModeSymlink != 0:
			target, inside := l.insideRoot(abs)
			if !inside {
				l.issue(path, "Symbolic link points outside the collection; it was not loaded.")
				continue
			}
			if info, err := os.Stat(target); err == nil && info.Mode().IsRegular() && strings.HasSuffix(name, requestSuffix) {
				l.loadRequest(abs, path, parent, restrictSymbolicLink)
			} else {
				l.issue(path, "Symbolic links to folders are not followed.")
			}
		case entry.IsDir():
			manifest := filepath.Join(abs, FolderManifestName)
			info, err := os.Lstat(manifest)
			if err != nil || !info.Mode().IsRegular() && info.Mode()&fs.ModeSymlink == 0 {
				continue
			}
			if info.Mode()&fs.ModeSymlink != 0 {
				l.issue(path+"/"+FolderManifestName, "folder.json is a symbolic link; the folder was not loaded.")
				continue
			}
			if id, ok := l.loadFolder(manifest, path+"/"+FolderManifestName, parent); ok {
				if err := l.walk(abs, path, &id); err != nil {
					return err
				}
			}
		case strings.HasSuffix(name, requestSuffix):
			l.loadRequest(abs, path, parent, nil)
		}
	}
	return nil
}

func (l *loader) loadEnvironments() {
	dir := filepath.Join(l.root, EnvironmentsDirectory)
	info, err := os.Lstat(dir)
	if err != nil {
		return
	}
	if info.Mode()&fs.ModeSymlink != 0 {
		l.issue(EnvironmentsDirectory, "The environments folder is a symbolic link; it was not loaded.")
		return
	}
	if !info.IsDir() {
		return
	}
	entries, _ := os.ReadDir(dir)
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") || !strings.HasSuffix(name, environmentSuffix) {
			continue
		}
		abs := filepath.Join(dir, name)
		path := EnvironmentsDirectory + "/" + name
		var restriction *Restriction
		if entry.Type()&fs.ModeSymlink != 0 {
			if _, inside := l.insideRoot(abs); !inside {
				l.issue(path, "Symbolic link points outside the collection; it was not loaded.")
				continue
			}
			restriction = restrictSymbolicLink
		}
		doc, unknown, fingerprint, ok := read(l, abs, path, model.ReadEnvironment)
		if !ok {
			continue
		}
		if r := unsupported(unknown); r != nil {
			restriction = r
		}
		l.environments = append(l.environments, EnvironmentEntry{Document: doc, RelativePath: path, Restriction: restriction, Fingerprint: fingerprint})
	}
}

func (l *loader) loadFolder(abs, path string, parent *model.ID) (model.ID, bool) {
	manifest, unknown, fingerprint, ok := read(l, abs, path, model.ReadFolder)
	if !ok {
		return model.ID{}, false
	}
	l.folders = append(l.folders, FolderEntry{Manifest: manifest, Parent: parent, RelativePath: path, Restriction: unsupported(unknown), Fingerprint: fingerprint})
	return manifest.ID, true
}

func (l *loader) loadRequest(abs, path string, parent *model.ID, restriction *Restriction) {
	doc, unknown, fingerprint, ok := read(l, abs, path, model.ReadRequest)
	if !ok {
		return
	}
	if r := unsupported(unknown); r != nil {
		restriction = r
	}
	l.requests = append(l.requests, RequestEntry{Document: doc, Parent: parent, RelativePath: path, Restriction: restriction, Fingerprint: fingerprint})
}

func read[T any](l *loader, abs, path string, decode func([]byte) (T, []string, error)) (T, []string, Fingerprint, bool) {
	var zero T
	data, err := os.ReadFile(abs)
	if err != nil {
		l.issue(path, "The file could not be read.")
		return zero, nil, "", false
	}
	value, unknown, err := decode(data)
	if newer, ok := errors.AsType[*model.NewerSchemaError](err); ok {
		l.issue(path, "Uses schema version "+strconv.Itoa(newer.Version)+" and needs a newer version of Tavo; not loaded.")
		return zero, nil, "", false
	}
	if err != nil {
		l.issue(path, "Not loaded: "+err.Error())
		return zero, nil, "", false
	}
	fingerprint := FingerprintOf(data)
	l.fingerprints[path] = fingerprint
	if len(unknown) > 0 {
		l.issue(path, "Read-only: "+unsupported(unknown).String())
	}
	return value, unknown, fingerprint, true
}

// markDuplicates makes every entry sharing an id read-only: they are ambiguous targets for saving.
func (l *loader) markDuplicates() {
	count := map[model.ID]int{}
	for _, r := range l.requests {
		count[r.ID()]++
	}
	for i := range l.requests {
		if count[l.requests[i].ID()] > 1 {
			if l.requests[i].Restriction == nil {
				l.requests[i].Restriction = restrictDuplicateID
			}
			l.issue(l.requests[i].RelativePath, "Read-only: "+restrictDuplicateID.String())
		}
	}
	clear(count)
	for _, f := range l.folders {
		count[f.ID()]++
	}
	for i := range l.folders {
		if count[l.folders[i].ID()] > 1 {
			if l.folders[i].Restriction == nil {
				l.folders[i].Restriction = restrictDuplicateID
			}
			l.issue(l.folders[i].RelativePath, "Read-only: "+restrictDuplicateID.String())
		}
	}
	clear(count)
	for _, e := range l.environments {
		count[e.ID()]++
	}
	for i := range l.environments {
		if count[l.environments[i].ID()] > 1 {
			if l.environments[i].Restriction == nil {
				l.environments[i].Restriction = restrictDuplicateID
			}
			l.issue(l.environments[i].RelativePath, "Read-only: "+restrictDuplicateID.String())
		}
	}
}
