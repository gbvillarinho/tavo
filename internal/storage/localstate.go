package storage

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/gbvillarinho/tavo/internal/jsonfile"
	"github.com/gbvillarinho/tavo/internal/model"
)

// LocalState is this computer's private state: the collections in the workspace, with their local
// identity, selected environment and local overrides, plus the global variables. Kept in local.json in
// the private local directory, never in a collection. The app writes it; the CLI only reads it.
type LocalState struct {
	Collections []LocalCollection       `json:"collections"`
	Globals     []model.VariableBinding `json:"globals"`
}

// LocalCollection is one collection in the workspace. ID is its local identity: secret values,
// overrides and open tabs are keyed by it, so two copies of the same collection never share them by accident.
type LocalCollection struct {
	ID model.ID `json:"id"`
	// ManifestID is the id in its collection.json, to recognize the collection after it moved.
	ManifestID *model.ID `json:"manifestID,omitempty"`
	// Bookmark is the macOS bookmark the Swift app kept (base64). Kept as is and not used: this app is
	// not sandboxed, so Path is enough.
	Bookmark string `json:"bookmark"`
	// Path is the canonical path where it was last found.
	Path              string    `json:"path"`
	ActiveEnvironment *model.ID `json:"activeEnvironment,omitempty"`
	// Overrides are this computer's values for shared literal bindings, keyed by binding id.
	Overrides map[string]string `json:"overrides"`
	// InSidebar is false once removed from the sidebar. The entry is kept so that adding the collection
	// again finds its secret values, overrides and environment.
	InSidebar bool `json:"inSidebar"`
	// FileID identifies the folder itself, so a rename next to where it was is followed. The Swift app used
	// the bookmark for that.
	FileID string `json:"fileID,omitempty"`
}

// CollectionAt returns the workspace entry for a collection directory, preferring one in the sidebar.
func (s LocalState) CollectionAt(path string) (LocalCollection, bool) {
	var fallback *LocalCollection
	for i, c := range s.Collections {
		if c.Path != path {
			continue
		}
		if c.InSidebar {
			return c, true
		}
		if fallback == nil {
			fallback = &s.Collections[i]
		}
	}
	if fallback != nil {
		return *fallback, true
	}
	return LocalCollection{}, false
}

// OverrideValues returns the overrides keyed by binding id, skipping keys that are not ids.
func (c LocalCollection) OverrideValues() map[model.ID]string {
	out := map[model.ID]string{}
	for key, value := range c.Overrides {
		if id, err := model.ParseID(key); err == nil {
			out[id] = value
		}
	}
	return out
}

const (
	// StateFileName is the name of LocalState's file in the support directory.
	StateFileName = "local.json"
)

// SupportDirectory is Tavo's private local directory: ~/Library/Application Support/Tavo on macOS (the
// Swift app's), %AppData%\Tavo on Windows and ~/.config/Tavo on Linux. TAVO_SUPPORT_DIRECTORY overrides
// it, for tests and isolated runs.
func SupportDirectory() (string, error) {
	if dir := os.Getenv("TAVO_SUPPORT_DIRECTORY"); dir != "" {
		return dir, nil
	}
	config, err := os.UserConfigDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(config, "Tavo"), nil
}

// JournalDirectory is where the app records multi-file collection operations until they finish.
func JournalDirectory(support string) string { return filepath.Join(support, "Journal") }

// ReadLocalFile decodes a file in the support directory into v. It reports false if the file doesn't
// exist. A file that exists but can't be read is an error, and callers must never overwrite it.
func ReadLocalFile(support, name string, v any) (bool, error) {
	data, err := os.ReadFile(filepath.Join(support, name))
	if errors.Is(err, fs.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, json.Unmarshal(data, v)
}

// WriteLocalFile atomically replaces a file in the support directory with value (a jsonfile value),
// leaving it and the directory owner-only even if they were widened.
func WriteLocalFile(support, name string, value any) error {
	data, err := jsonfile.Marshal(value)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(support, 0o700); err != nil {
		return err
	}
	os.Chmod(support, 0o700)
	path := filepath.Join(support, name)
	_, statErr := os.Stat(path)
	if err := writeFile(path, data, statErr == nil); err != nil {
		return err
	}
	return os.Chmod(path, 0o600)
}

// Object is LocalState in its file format.
func (s LocalState) Object() jsonfile.Object {
	collections := make([]any, len(s.Collections))
	for i, c := range s.Collections {
		overrides := jsonfile.Object{}
		for k, v := range c.Overrides {
			overrides[k] = v
		}
		o := jsonfile.Object{"id": c.ID, "bookmark": c.Bookmark, "path": c.Path, "overrides": overrides, "inSidebar": c.InSidebar}
		if c.ManifestID != nil {
			o["manifestID"] = *c.ManifestID
		}
		if c.FileID != "" {
			o["fileID"] = c.FileID
		}
		if c.ActiveEnvironment != nil {
			o["activeEnvironment"] = *c.ActiveEnvironment
		}
		collections[i] = o
	}
	return jsonfile.Object{"collections": collections, "globals": model.BindingObjects(s.Globals)}
}
