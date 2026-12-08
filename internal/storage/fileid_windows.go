package storage

import (
	"fmt"
	"os"
	"syscall"
)

// FileID identifies a file or directory itself, whatever its name: a rename keeps it and a copy gets a
// new one. It is empty when the file can't be examined.
func FileID(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	var info syscall.ByHandleFileInformation
	if err := syscall.GetFileInformationByHandle(syscall.Handle(f.Fd()), &info); err != nil {
		return ""
	}
	return fmt.Sprintf("%d:%d:%d", info.VolumeSerialNumber, info.FileIndexHigh, info.FileIndexLow)
}
