// Package lock makes sure only one process drives a data folder.
//
// The engine owns the database, the outbox and the connection for a data
// folder. Two engines on one folder could both send a queued message or
// both import the old cache, so the engine takes this lock before it opens
// anything, and a second process (kcli beside the running app, a second copy
// of the app) finds out here instead of later.
//
// The lock is on a file of its own, <dir>/engine.lock, held by the operating
// system for as long as the process lives: a crash releases it.
package lock

import (
	"errors"
	"os"
	"path/filepath"
)

// ErrHeld means another process holds the data folder.
var ErrHeld = errors.New("this data folder is in use by another kMessage process")

// Lock is a held lock. Release it to let another process in.
type Lock struct {
	f *os.File
}

// Acquire takes the lock for dir without waiting. It returns ErrHeld when
// another process has it.
func Acquire(dir string) (*Lock, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(filepath.Join(dir, "engine.lock"), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	if err := tryLock(f); err != nil {
		f.Close()
		return nil, err
	}
	return &Lock{f: f}, nil
}

// Release gives the lock up. Safe to call twice and on a nil Lock.
func (l *Lock) Release() {
	if l == nil || l.f == nil {
		return
	}
	unlock(l.f)
	l.f.Close()
	l.f = nil
}
