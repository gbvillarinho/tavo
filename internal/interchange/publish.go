package interchange

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/gbvillarinho/tavo/internal/model"
	"github.com/gbvillarinho/tavo/internal/storage"
)

// The states of a destination before publishing.
const (
	DestinationAvailable = "available"
	// DestinationFile is an existing regular file; replacing it needs its fingerprint.
	DestinationFile      = "existingFile"
	DestinationDirectory = "existingDirectory"
	DestinationUnusable  = "unusable"
)

type Destination struct {
	Kind        string              `json:"kind"`
	Fingerprint storage.Fingerprint `json:"fingerprint,omitempty"`
	Reason      string              `json:"reason,omitempty"`
}

// Inspect describes what is at destination, for the review and the Replace decision.
func Inspect(destination string) Destination {
	info, err := os.Lstat(destination)
	switch {
	case errors.Is(err, fs.ErrNotExist):
		return Destination{Kind: DestinationAvailable}
	case err != nil:
		return Destination{Kind: DestinationUnusable, Reason: err.Error()}
	case info.Mode().IsRegular():
		data, err := os.ReadFile(destination)
		if err != nil {
			return Destination{Kind: DestinationUnusable, Reason: "It can't be read."}
		}
		return Destination{Kind: DestinationFile, Fingerprint: storage.FingerprintOf(data)}
	case info.IsDir():
		return Destination{Kind: DestinationDirectory}
	case info.Mode()&fs.ModeSymlink != 0:
		return Destination{Kind: DestinationUnusable, Reason: "It is a symbolic link."}
	}
	return Destination{Kind: DestinationUnusable, Reason: "It is not a regular file or folder."}
}

type PublishOptions struct {
	AllowLossy bool
	// Replacing is the fingerprint of the existing file the user agreed to replace; without it,
	// publishing never replaces anything.
	Replacing storage.Fingerprint
}

// Publish writes a reviewed export at destination and returns the published path. The complete result is
// staged in a hidden sibling, read back and compared, and then moved into place with one rename:
//   - a new file or directory is published exclusively and never replaces anything that appeared meanwhile;
//   - an existing regular file is replaced only with the fingerprint that was reviewed, if it still has it;
//   - an existing directory is never replaced (that could delete unrelated contents).
//
// Before the rename, an error or cancellation removes the stage this call created and nothing else. If
// the process dies while staging, a hidden ".….tavo-export" item can remain; Tavo never deletes one it
// didn't create in this call.
func Publish(ctx context.Context, plan *ExportPlan, destination string, options PublishOptions) (string, error) {
	if blockers := plan.Blockers(options.AllowLossy); len(blockers) > 0 {
		return "", &ExportError{Kind: ExportBlocked, Findings: blockers}
	}
	layout := plan.Artifact.Layout
	if layout == LayoutText {
		return "", exportError(ExportDestination, "cURL output is text for standard output or the clipboard.")
	}
	cancelled := func() error {
		if ctx.Err() != nil {
			return exportError(ExportCancelled, "")
		}
		return nil
	}
	if err := cancelled(); err != nil {
		return "", err
	}
	if err := plan.Source.Revalidate(); err != nil {
		return "", err
	}

	destination, err := filepath.Abs(destination)
	if err != nil {
		return "", exportError(ExportDestination, err.Error())
	}
	name := filepath.Base(destination)
	if name == "." || name == ".." || name == string(filepath.Separator) {
		return "", exportError(ExportDestination, "“"+name+"” can't be used as a name.")
	}
	parent, err := filepath.EvalSymlinks(filepath.Dir(destination))
	if err != nil {
		return "", exportError(ExportDestination, "“"+filepath.Dir(destination)+"” can't be opened: "+err.Error()+".")
	}
	target := filepath.Join(parent, name)
	inside := func(path, directory string) bool {
		rel, err := filepath.Rel(directory, path)
		return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
	}
	if inside(target, plan.Source.Root) || inside(plan.Source.Root, target) {
		return "", exportError(ExportDestination, "Choose a location outside the collection being exported.")
	}
	// Every staging operation goes through this root, which refuses paths and links that leave it.
	directory, err := os.OpenRoot(parent)
	if err != nil {
		return "", exportError(ExportDestination, "“"+parent+"” can't be opened: "+err.Error()+".")
	}
	defer directory.Close()
	if err := checkTarget(directory, name, layout, options.Replacing); err != nil {
		return "", err
	}

	stage := "." + name + "." + model.NewID().String() + ".tavo-export"
	committed := false
	defer func() {
		if !committed {
			directory.RemoveAll(stage)
		}
	}()
	switch layout {
	case LayoutFile:
		if len(plan.Artifact.Files) != 1 {
			return "", exportError(ExportWrite, "Nothing to write.")
		}
		data := plan.Artifact.Files[0].Data
		if err := writeStaged(directory, stage, data); err != nil {
			return "", writeError("create a file", err)
		}
		if err := verifyStaged(directory, stage, data); err != nil {
			return "", err
		}
		// A replaced file keeps its permission bits, so exporting over it never widens access.
		if options.Replacing != "" {
			if info, err := directory.Lstat(name); err == nil {
				if err := directory.Chmod(stage, info.Mode().Perm()); err != nil {
					return "", writeError("keep the file's permissions", err)
				}
			}
		}
	case LayoutDirectory:
		if err := directory.Mkdir(stage, 0o755); err != nil {
			return "", writeError("create the staging folder", err)
		}
		for _, f := range plan.Artifact.Files {
			if err := cancelled(); err != nil {
				return "", err
			}
			if !fs.ValidPath(f.Path) || f.Path == "." {
				return "", exportError(ExportWrite, "Invalid path in the export.")
			}
			staged := path.Join(stage, f.Path)
			if err := directory.MkdirAll(path.Dir(staged), 0o755); err != nil {
				return "", writeError("create a folder", err)
			}
			if err := writeStaged(directory, staged, f.Data); err != nil {
				return "", writeError("create a file", err)
			}
		}
		// Validate the staged tree against the plan before it becomes visible.
		for _, f := range plan.Artifact.Files {
			if err := verifyStaged(directory, path.Join(stage, f.Path), f.Data); err != nil {
				return "", err
			}
		}
	}

	if err := cancelled(); err != nil {
		return "", err
	}
	if err := plan.Source.Revalidate(); err != nil {
		return "", err
	}
	if err := checkTarget(directory, name, layout, options.Replacing); err != nil {
		return "", err
	}
	if options.Replacing == "" {
		err = storage.RenameExclusive(filepath.Join(parent, stage), target)
	} else {
		err = os.Rename(filepath.Join(parent, stage), target)
	}
	if errors.Is(err, fs.ErrExist) {
		return "", exportError(ExportDestination, "“"+name+"” appeared while exporting. Nothing was replaced; choose another name.")
	}
	if err != nil {
		return "", writeError("move the export into place", err)
	}
	committed = true
	return target, nil
}

func checkTarget(directory *os.Root, name, layout string, reviewed storage.Fingerprint) error {
	info, err := directory.Lstat(name)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return writeError("inspect “"+name+"”", err)
	}
	refuse := func(reason string) error { return exportError(ExportDestination, reason) }
	switch {
	case info.Mode().IsRegular() && layout == LayoutFile:
		if reviewed == "" {
			return refuse("“" + name + "” already exists. Choose Replace to overwrite it, or another name.")
		}
		current, err := directory.ReadFile(name)
		if err != nil {
			return writeError("read “"+name+"”", err)
		}
		if storage.FingerprintOf(current) != reviewed {
			return refuse("“" + name + "” changed since you chose to replace it. Nothing was written; review it and try again.")
		}
		return nil
	case info.IsDir():
		return refuse("A folder named “" + name + "” already exists. Choose a new name; Tavo never replaces a folder.")
	case info.Mode()&fs.ModeSymlink != 0:
		return refuse("“" + name + "” is a symbolic link. Choose another name.")
	}
	return refuse("“" + name + "” already exists. Choose another name.")
}

// writeStaged creates a new file and flushes it, never replacing an existing item.
func writeStaged(directory *os.Root, name string, data []byte) error {
	f, err := directory.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
	if err != nil {
		return err
	}
	_, err = io.Copy(f, bytes.NewReader(data))
	if err == nil {
		err = f.Sync()
	}
	return errors.Join(err, f.Close())
}

func verifyStaged(directory *os.Root, name string, data []byte) error {
	written, err := directory.ReadFile(name)
	if err != nil {
		return writeError("read back a file", err)
	}
	if !bytes.Equal(written, data) {
		return exportError(ExportWrite, "A staged file didn't read back as written.")
	}
	return nil
}

func writeError(action string, err error) error {
	switch {
	case errors.Is(err, syscall.ENOSPC):
		return exportError(ExportWrite, "The disk is full.")
	case errors.Is(err, fs.ErrPermission) || errors.Is(err, syscall.EROFS):
		return exportError(ExportDestination, "Tavo doesn't have permission to write there ("+err.Error()+").")
	}
	return exportError(ExportWrite, "Couldn't "+action+": "+err.Error()+".")
}
