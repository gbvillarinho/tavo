package storage

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/gbvillarinho/tavo/internal/model"
)

// ErrorKind classifies storage errors so callers (and the UI) can react to each case.
type ErrorKind string

const (
	NotACollection          ErrorKind = "notACollection"
	InvalidFile             ErrorKind = "invalidFile"
	NewerSchema             ErrorKind = "newerSchema"
	AlreadyExists           ErrorKind = "alreadyExists"
	ReadOnly                ErrorKind = "readOnly"
	ModifiedExternally      ErrorKind = "modifiedExternally"
	Missing                 ErrorKind = "missing"
	ContainsSensitiveValues ErrorKind = "containsSensitiveValues"
	UnknownFolder           ErrorKind = "unknownFolder"
	UnknownItem             ErrorKind = "unknownItem"
	InvalidMove             ErrorKind = "invalidMove"
	WriteFailed             ErrorKind = "writeFailed"
)

// Error is a storage failure. Path is relative to the collection root, except for NotACollection,
// AlreadyExists on a new collection and WriteFailed on the journal, which carry absolute paths.
type Error struct {
	Kind    ErrorKind
	Path    string
	Reason  string
	Names   []string
	Version int
}

func (e *Error) Error() string {
	switch e.Kind {
	case NotACollection:
		return "“" + e.Path + "” is not a Tavo collection: it has no readable collection.json."
	case InvalidFile:
		return "“" + e.Path + "” could not be read: " + e.Reason
	case NewerSchema:
		return fmt.Sprintf("“%s” uses schema version %d, which needs a newer version of Tavo. It was left unchanged.", e.Path, e.Version)
	case AlreadyExists:
		return "“" + e.Path + "” already exists. Choose another name or location."
	case ReadOnly:
		return "“" + e.Path + "” can't be saved: " + e.Reason
	case ModifiedExternally:
		return "“" + e.Path + "” was changed outside Tavo since it was opened. Your edits were not saved and the file was left unchanged."
	case Missing:
		return "“" + e.Path + "” was moved or deleted outside Tavo. Your edits were not saved."
	case ContainsSensitiveValues:
		return "These values may be credentials and would be written in plain text: " + strings.Join(e.Names, ", ") + "."
	case UnknownFolder:
		return "The destination folder is no longer part of the collection."
	case UnknownItem:
		return "The item is no longer part of the collection."
	case InvalidMove:
		return e.Reason
	default:
		return "“" + e.Path + "” could not be saved: " + e.Reason
	}
}

// Is matches another *Error of the same kind, and of the same path when the target names one.
func (e *Error) Is(target error) bool {
	t, ok := target.(*Error)
	return ok && t.Kind == e.Kind && (t.Path == "" || t.Path == e.Path)
}

// KindOf returns the kind of a storage error, or "" for any other error.
func KindOf(err error) ErrorKind {
	if e, ok := errors.AsType[*Error](err); ok {
		return e.Kind
	}
	return ""
}

// Fingerprint is the SHA-256 (hex) of a file's bytes as Tavo last read or wrote them. Saves and
// multi-file operations compare it with the file on disk, so a change made elsewhere is never
// overwritten unseen.
type Fingerprint string

func FingerprintOf(data []byte) Fingerprint {
	sum := sha256.Sum256(data)
	return Fingerprint(hex.EncodeToString(sum[:]))
}

// fingerprintOfFile returns the fingerprint of the file at path, or "" if it can't be read.
func fingerprintOfFile(path string) Fingerprint {
	data, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return FingerprintOf(data)
}

// temporarySuffix marks in-progress write files. A crash can leave one behind; it is hidden and ignored
// on open, never deleted, because Tavo cannot prove it created a file with that name.
const temporarySuffix = ".tavo-tmp"

// writeFile writes through a same-directory temporary file, flushed to disk, then renamed into place.
// With replacing false the rename fails (fs.ErrExist) instead of replacing a file that appeared
// meanwhile. Atomic for readers, but it cannot stop another process writing between a caller's check
// and the rename. New files are owner-only (0600); a replaced file keeps its permission bits, so a save
// never widens them.
func writeFile(path string, data []byte, replacing bool) error {
	temporary := filepath.Join(filepath.Dir(path), "."+filepath.Base(path)+"."+model.NewID().String()+temporarySuffix)
	f, err := os.OpenFile(temporary, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	cleanup := func(err error) error {
		f.Close()
		os.Remove(temporary)
		return err
	}
	if replacing {
		if info, err := os.Stat(path); err == nil {
			if err := f.Chmod(info.Mode().Perm()); err != nil {
				return cleanup(err)
			}
		}
	}
	if _, err := f.Write(data); err != nil {
		return cleanup(err)
	}
	if err := syncFile(f); err != nil {
		return cleanup(err)
	}
	if err := f.Close(); err != nil {
		os.Remove(temporary)
		return err
	}
	if replacing {
		err = os.Rename(temporary, path)
	} else {
		err = RenameExclusive(temporary, path)
	}
	if err != nil {
		os.Remove(temporary)
		return err
	}
	return nil
}

// PublishNewDirectory builds files (relative path → bytes) in a hidden staging sibling of target and
// renames it into place exclusively, so the directory appears complete or not at all. Anything already
// at target is never replaced; on error only the stage is removed.
func PublishNewDirectory(target string, files map[string][]byte, cancelled func() bool) error {
	target = filepath.Clean(target)
	if _, err := os.Lstat(target); err == nil {
		return &Error{Kind: AlreadyExists, Path: target}
	}
	staging := filepath.Join(filepath.Dir(target), "."+filepath.Base(target)+"."+model.NewID().String()+".tavo-staging")
	fail := func(err error) error {
		os.RemoveAll(staging)
		if _, ok := errors.AsType[*Error](err); ok || errors.Is(err, ErrCancelled) {
			return err
		}
		return &Error{Kind: WriteFailed, Path: target, Reason: err.Error()}
	}
	if err := os.Mkdir(staging, 0o755); err != nil {
		return fail(err)
	}
	for _, rel := range slices.Sorted(maps.Keys(files)) {
		if cancelled != nil && cancelled() {
			return fail(ErrCancelled)
		}
		path := filepath.Join(staging, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			return fail(err)
		}
		if err := writeFile(path, files[rel], false); err != nil {
			return fail(err)
		}
	}
	if cancelled != nil && cancelled() {
		return fail(ErrCancelled)
	}
	if err := RenameExclusive(staging, target); err != nil {
		if errors.Is(err, fs.ErrExist) {
			return fail(&Error{Kind: AlreadyExists, Path: target})
		}
		return fail(err)
	}
	return nil
}

// ErrCancelled is returned by PublishNewDirectory when its cancelled function reported true.
var ErrCancelled = errors.New("cancelled")
