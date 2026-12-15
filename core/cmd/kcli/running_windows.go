package main

import (
	"os"
	"path/filepath"

	"golang.org/x/sys/windows"
)

// previousAppRunning reports whether a kMessage app has dir open: it holds
// a lock on <dir>/kmessage.lock while it runs. The lock is tried and given
// straight back.
func previousAppRunning(dir string) bool {
	f, err := os.OpenFile(filepath.Join(dir, "kmessage.lock"), os.O_RDWR, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	var ol windows.Overlapped
	h := windows.Handle(f.Fd())
	if err := windows.LockFileEx(h, windows.LOCKFILE_EXCLUSIVE_LOCK|windows.LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ol); err != nil {
		return true
	}
	_ = windows.UnlockFileEx(h, 0, 1, 0, &ol)
	return false
}
