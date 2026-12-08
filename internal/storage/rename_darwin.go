package storage

import (
	"os"

	"golang.org/x/sys/unix"
)

// RenameExclusive renames from to to, failing with an error satisfying errors.Is(err, fs.ErrExist)
// instead of replacing anything already at to.
func RenameExclusive(from, to string) error {
	if err := unix.RenamexNp(from, to, unix.RENAME_EXCL); err != nil {
		return &os.LinkError{Op: "rename", Old: from, New: to, Err: err}
	}
	return nil
}

// syncFile flushes the drive cache too (F_FULLFSYNC), falling back to fsync where unsupported, such as
// on network volumes.
func syncFile(f *os.File) error {
	if _, err := unix.FcntlInt(f.Fd(), unix.F_FULLFSYNC, 0); err == nil {
		return nil
	}
	return f.Sync()
}
