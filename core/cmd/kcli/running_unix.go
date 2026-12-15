//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"syscall"
)

// previousAppRunning reports whether a kMessage app has dir open. Every
// version's app holds a lock on <dir>/kmessage.lock while it runs (see
// app/lib/services/single_instance.dart). The lock is only asked about,
// never taken, so asking can't make a second app think the folder is free.
func previousAppRunning(dir string) bool {
	f, err := os.Open(filepath.Join(dir, "kmessage.lock"))
	if err != nil {
		return false
	}
	defer f.Close()
	lk := syscall.Flock_t{Type: syscall.F_WRLCK, Whence: 0}
	if err := syscall.FcntlFlock(f.Fd(), syscall.F_GETLK, &lk); err != nil {
		return false
	}
	return lk.Type != syscall.F_UNLCK
}
