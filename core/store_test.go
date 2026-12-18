package kcore

import (
	"bytes"
	"errors"
	"os"
	"testing"

	"github.com/rs/zerolog"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
)

func testLog() zerolog.Logger { return zerolog.Nop() }

// fakeKeys stands in for the system keyring.
type fakeKeys struct {
	key     []byte
	down    error // set: the keyring can't be reached
	created int
}

func (k *fakeKeys) Key(create bool) ([]byte, error) {
	if k.down != nil {
		return nil, k.down
	}
	if k.key == nil {
		if !create {
			return nil, ErrNoKey
		}
		k.key = bytes.Repeat([]byte{7}, 32)
		k.created++
	}
	return k.key, nil
}

func sessionWith(sid string) *libgm.AuthData {
	ad := libgm.NewAuthData()
	ad.SetCookies(map[string]string{"SID": sid})
	return ad
}

func sid(t *testing.T, s *SessionStore) string {
	t.Helper()
	ad, err := s.Load()
	if err != nil {
		t.Fatalf("load: %v", err)
	}
	return ad.Cookies["SID"]
}

func TestSessionEncryptedWithKeyringKey(t *testing.T) {
	keys := &fakeKeys{}
	s := NewSessionStore(t.TempDir())
	s.Keys = keys
	if err := s.Save(sessionWith("secret-cookie")); err != nil {
		t.Fatal(err)
	}
	raw, _ := os.ReadFile(s.Path)
	if bytes.Contains(raw, []byte("secret-cookie")) || bytes.Contains(raw, []byte("SID")) {
		t.Fatalf("session file is readable: %s", raw)
	}
	if s.Storage() != "keyring" {
		t.Fatalf("storage = %q", s.Storage())
	}
	if st, _ := os.Stat(s.Path); st.Mode().Perm() != 0o600 {
		t.Fatalf("mode = %v", st.Mode().Perm())
	}

	// A later run: a new store, the same keyring.
	again := &SessionStore{Path: s.Path, Keys: keys}
	if got := sid(t, again); got != "secret-cookie" {
		t.Fatalf("SID = %q", got)
	}
	if keys.created != 1 {
		t.Fatalf("key created %d times", keys.created)
	}
}

func TestPlainSessionMigratesOnNextSave(t *testing.T) {
	s := NewSessionStore(t.TempDir())
	if err := s.Save(sessionWith("old")); err != nil { // an earlier version: no keys
		t.Fatal(err)
	}
	if s.Storage() != "file" {
		t.Fatalf("storage = %q", s.Storage())
	}
	s.Keys = &fakeKeys{}
	if got := sid(t, s); got != "old" {
		t.Fatalf("plain file must still load, SID = %q", got)
	}
	if err := s.Save(sessionWith("new")); err != nil {
		t.Fatal(err)
	}
	if s.Storage() != "keyring" || sid(t, s) != "new" {
		t.Fatalf("not migrated: storage = %q", s.Storage())
	}
}

func TestNoKeyringStaysPlain(t *testing.T) {
	s := NewSessionStore(t.TempDir())
	s.Keys = &fakeKeys{down: errors.New("org.freedesktop.secrets was not provided")}
	if err := s.Save(sessionWith("x")); err != nil {
		t.Fatalf("a system without a keyring must still work: %v", err)
	}
	if s.Storage() != "file" || sid(t, s) != "x" {
		t.Fatalf("storage = %q", s.Storage())
	}
}

func TestLockedKeyringNeverDestroysTheSession(t *testing.T) {
	keys := &fakeKeys{}
	dir := t.TempDir()
	s := NewSessionStore(dir)
	s.Keys = keys
	if err := s.Save(sessionWith("kept")); err != nil {
		t.Fatal(err)
	}
	before, _ := os.ReadFile(s.Path)

	// Next run, the keyring is locked or not running.
	locked := &SessionStore{Path: s.Path, Keys: &fakeKeys{down: errors.New("keyring is locked")}}
	if _, err := locked.Load(); !errors.Is(err, ErrSessionLocked) {
		t.Fatalf("load: %v", err)
	}
	if err := locked.Save(sessionWith("would overwrite")); !errors.Is(err, ErrSessionLocked) {
		t.Fatalf("save must refuse, got %v", err)
	}
	after, _ := os.ReadFile(s.Path)
	if !bytes.Equal(before, after) {
		t.Fatal("the encrypted session was overwritten")
	}
	// The core still counts it as paired (no pairing screen over it), and
	// reports the lock as an error to retry, not as a sign-out.
	c := New(dir, testLog())
	c.Store.Keys = locked.Keys
	if !c.HasSession() {
		t.Fatal("HasSession = false for a locked session")
	}
	if err := c.Connect(t.Context()); !errors.Is(err, ErrSessionLocked) || c.State() == StateReauthRequired {
		t.Fatalf("connect: err=%v state=%s", err, c.State())
	}

	// The keyring comes back: everything is as it was.
	if got := sid(t, &SessionStore{Path: s.Path, Keys: keys}); got != "kept" {
		t.Fatalf("SID = %q", got)
	}
}

func TestLostKeyMeansSigningInAgain(t *testing.T) {
	dir := t.TempDir()
	s := NewSessionStore(dir)
	s.Keys = &fakeKeys{}
	if err := s.Save(sessionWith("x")); err != nil {
		t.Fatal(err)
	}
	for name, keys := range map[string]KeySource{
		"key deleted from the keyring": &fakeKeys{},
		"a different key":              StaticKey(bytes.Repeat([]byte{9}, 32)),
	} {
		lost := &SessionStore{Path: s.Path, Keys: keys}
		if _, err := lost.Load(); !errors.Is(err, ErrSessionKey) {
			t.Fatalf("%s: load: %v", name, err)
		}
		c := New(dir, testLog())
		c.Store.Keys = keys
		if err := c.Connect(t.Context()); err == nil || c.State() != StateReauthRequired {
			t.Fatalf("%s: connect: err=%v state=%s", name, err, c.State())
		}
	}
}

func TestStaticKeyMustBe32Bytes(t *testing.T) {
	s := NewSessionStore(t.TempDir())
	s.Keys = StaticKey([]byte("short"))
	// Treated like a missing keyring: plain, never a weak cipher.
	if err := s.Save(sessionWith("x")); err != nil || s.Storage() != "file" {
		t.Fatalf("err=%v storage=%q", err, s.Storage())
	}
}

func TestTrimLog(t *testing.T) {
	path := t.TempDir() + "/kcore.log"
	var b bytes.Buffer
	for i := 0; i < 1000; i++ {
		b.WriteString("{\"line\":" + string(rune('0'+i%10)) + "}\n")
	}
	if err := os.WriteFile(path, b.Bytes(), 0o600); err != nil {
		t.Fatal(err)
	}
	// Under the limit: untouched.
	if err := TrimLog(path, 1<<20, 100); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); len(got) != b.Len() {
		t.Fatalf("trimmed a small log to %d bytes", len(got))
	}
	// Over it: the newest part stays, starting at a whole line.
	if err := TrimLog(path, 1000, 105); err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(path)
	if len(got) == 0 || len(got) > 105 || got[0] != '{' || !bytes.HasSuffix(b.Bytes(), got) {
		t.Fatalf("kept %d bytes: %q", len(got), got)
	}
}

func TestDamagedSessionAsksToPairAgain(t *testing.T) {
	for _, keyring := range []bool{false, true} {
		dir := t.TempDir()
		s := NewSessionStore(dir)
		if keyring {
			s.Keys = &fakeKeys{}
		}
		if err := s.Save(sessionWith("x")); err != nil {
			t.Fatal(err)
		}
		data, _ := os.ReadFile(s.Path)
		if err := os.WriteFile(s.Path, data[:len(data)/2], 0o600); err != nil { // truncated
			t.Fatal(err)
		}
		if _, err := s.Load(); !errors.Is(err, ErrSessionCorrupt) {
			t.Fatalf("keyring=%v: load: %v", keyring, err)
		}
		// Even with the keyring locked: the file itself is the problem.
		c := New(dir, testLog())
		c.Store.Keys = &fakeKeys{down: errors.New("keyring is locked")}
		if err := c.Connect(t.Context()); !errors.Is(err, ErrSessionCorrupt) || c.State() != StateReauthRequired {
			t.Fatalf("keyring=%v: connect: %v, state %s", keyring, err, c.State())
		}
		// Pairing again replaces it.
		c.Store.Keys = s.Keys
		if err := c.Store.Save(sessionWith("new")); err != nil {
			t.Fatalf("keyring=%v: save over damaged file: %v", keyring, err)
		}
		if sid(t, c.Store) != "new" {
			t.Fatalf("keyring=%v: not replaced", keyring)
		}
	}
}
