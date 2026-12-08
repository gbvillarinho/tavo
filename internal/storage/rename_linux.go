package storage

import (
	"os"

	"golang.org/x/sys/unix"
)

// renameExclusive renames from to to, failing with an error satisfying errors.Is(err, fs.ErrExist)
// instead of replacing anything already at to.
func renameExclusive(from, to string) error {
	if err := unix.Renameat2(unix.AT_FDCWD, from, unix.AT_FDCWD, to, unix.RENAME_NOREPLACE); err != nil {
		return &os.LinkError{Op: "rename", Old: from, New: to, Err: err}
	}
	return nil
}

func syncFile(f *os.File) error { return f.Sync() }
