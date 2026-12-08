//go:build unix

package storage

import (
	"fmt"
	"os"
	"syscall"
)

// FileID identifies a file or directory itself, whatever its name: a rename keeps it and a copy gets a
// new one. It is empty when the file can't be examined.
func FileID(path string) string {
	info, err := os.Stat(path)
	if err != nil {
		return ""
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return ""
	}
	return fmt.Sprintf("%d:%d", stat.Dev, stat.Ino)
}
