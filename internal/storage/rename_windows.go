package storage

import (
	"os"

	"golang.org/x/sys/windows"
)

// renameExclusive renames from to to, failing with an error satisfying errors.Is(err, fs.ErrExist)
// instead of replacing anything already at to. Without MOVEFILE_REPLACE_EXISTING, MoveFileEx refuses
// an existing destination.
func renameExclusive(from, to string) error {
	f, err := windows.UTF16PtrFromString(from)
	if err != nil {
		return err
	}
	t, err := windows.UTF16PtrFromString(to)
	if err != nil {
		return err
	}
	if err := windows.MoveFileEx(f, t, windows.MOVEFILE_WRITE_THROUGH); err != nil {
		return &os.LinkError{Op: "rename", Old: from, New: to, Err: err}
	}
	return nil
}

func syncFile(f *os.File) error { return f.Sync() }
