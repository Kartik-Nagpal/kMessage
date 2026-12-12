//go:build (linux && !android) || windows

package kcore

import (
	"os"
	"testing"

	"github.com/zalando/go-keyring"
)

// The real system keyring. Off by default (it needs a desktop session and
// may ask to unlock): KMESSAGE_TEST_KEYRING=1 go test -run SystemKeyring .
func TestSystemKeyring(t *testing.T) {
	if os.Getenv("KMESSAGE_TEST_KEYRING") == "" {
		t.Skip("set KMESSAGE_TEST_KEYRING=1 to use the real keyring")
	}
	dir := t.TempDir()
	keys := OSKeySource(dir)
	t.Cleanup(func() { _ = keyring.Delete(keyringService, keys.(osKeyring).account) })

	if _, err := keys.Key(false); err != ErrNoKey {
		t.Fatalf("before any save: %v", err)
	}
	s := NewSessionStore(dir)
	s.Keys = keys
	if err := s.Save(sessionWith("in-the-keyring")); err != nil {
		t.Fatal(err)
	}
	if s.Storage() != "keyring" {
		t.Fatalf("storage = %q (is a keyring running?)", s.Storage())
	}
	// A new process: the key comes back from the keyring.
	if got := sid(t, &SessionStore{Path: s.Path, Keys: OSKeySource(dir)}); got != "in-the-keyring" {
		t.Fatalf("SID = %q", got)
	}
}
