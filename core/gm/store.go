package gm

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
)

// dataDirName is the data folder's name under the OS's per-user data root.
//
// rebuild-only (.next): while the rebuild is developed beside the installed
// app it must never open that app's folder (it would import and then delete
// its cache). Back to "kmessage" (Windows: "kMessage") at cutover.
const dataDirName = "kmessage-next"

// DefaultDataDir returns $XDG_DATA_HOME/<dataDirName> (or the OS equivalent).
func DefaultDataDir() string {
	if dir := os.Getenv("KMESSAGE_DATA_DIR"); dir != "" {
		return dir
	}
	if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
		return filepath.Join(xdg, dataDirName)
	}
	if runtime.GOOS == "windows" {
		if dir, err := os.UserConfigDir(); err == nil { // %AppData%
			return filepath.Join(dir, dataDirName)
		}
	}
	if home, err := os.UserHomeDir(); err == nil {
		return filepath.Join(home, ".local", "share", dataDirName)
	}
	return "kmessage-data"
}

// SessionStore persists libgm AuthData (keys, tachyon token, Google cookies):
// whoever reads it can read and send this account's messages.
//
// The file is rewritten on every connect and token refresh and is about 3 KB,
// more than some keyrings hold (Windows Credential Manager: 2.5 KB). So the
// file stays where it is and is encrypted (AES-256-GCM) with a key the
// operating system keeps: the desktop keyring, or the Android Keystore.
// Without a key source, or on a system with no keyring, it is a plain file
// only this user can read (0600), as it always was.
type SessionStore struct {
	Path string
	// Keys supplies the encryption key; nil stores the session in the clear.
	Keys KeySource
	// ReadOnly: the sign-in belongs to another running kMessage. It is read
	// and never written or deleted.
	ReadOnly bool

	mu  sync.Mutex
	key []byte // from Keys, once it has answered (the session is saved often)
}

func (s *SessionStore) sessionKey(create bool) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.key != nil {
		return s.key, nil
	}
	key, err := s.Keys.Key(create)
	if err != nil {
		return nil, err
	}
	if len(key) != 32 {
		return nil, fmt.Errorf("session key is %d bytes, want 32", len(key))
	}
	s.key = key
	return key, nil
}

// KeySource hands out the 32-byte key the session file is encrypted with.
type KeySource interface {
	// Key returns the stored key. With create, a missing key is made and
	// stored first; without, a missing key is ErrNoKey.
	Key(create bool) ([]byte, error)
}

// StaticKey is a key the caller already holds (Android: unwrapped by the
// Keystore before the core starts).
type StaticKey []byte

func (k StaticKey) Key(bool) ([]byte, error) {
	if len(k) != 32 {
		return nil, fmt.Errorf("session key is %d bytes, want 32", len(k))
	}
	return k, nil
}

func NewSessionStore(dataDir string) *SessionStore {
	return &SessionStore{Path: filepath.Join(dataDir, "session.json")}
}

var (
	ErrNoSession = errors.New("no saved session; run pairing first")
	// ErrNoKey: the key source has no key for this session.
	ErrNoKey = errors.New("no session key stored")
	// ErrSessionLocked: the session file is encrypted and its key can't be
	// had right now (keyring locked or not running). The file is intact;
	// nothing may overwrite it.
	ErrSessionLocked = errors.New("the saved session is encrypted and the system keyring isn't available")
	// ErrSessionKey: the file doesn't decrypt with the key on offer (the key
	// was replaced or the file damaged). Only pairing again helps.
	ErrSessionKey = errors.New("the saved session can't be decrypted")
)

// sealed is the on-disk form of an encrypted session.
type sealed struct {
	Version int    `json:"kmessage_session"`
	Nonce   []byte `json:"nonce"`
	Data    []byte `json:"data"`
}

// readSealed returns the envelope if the file holds one (nil for a plain
// session or no file).
func (s *SessionStore) readSealed() (*sealed, []byte, error) {
	data, err := os.ReadFile(s.Path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil, ErrNoSession
	} else if err != nil {
		return nil, nil, err
	}
	var env sealed
	if json.Unmarshal(data, &env) == nil && env.Version > 0 {
		return &env, data, nil
	}
	return nil, data, nil
}

// Exists reports whether a session file is there, readable right now or not.
func (s *SessionStore) Exists() bool {
	_, err := os.Stat(s.Path)
	return err == nil
}

// Storage says how the session is kept: "keyring" (encrypted, key held by
// the system), "file" (plain 0600 file) or "" (no session).
func (s *SessionStore) Storage() string {
	env, _, err := s.readSealed()
	switch {
	case err != nil:
		return ""
	case env != nil:
		return "keyring"
	}
	return "file"
}

func (s *SessionStore) Load() (*libgm.AuthData, error) {
	env, data, err := s.readSealed()
	if err != nil {
		return nil, err
	}
	if env != nil {
		if s.Keys == nil {
			return nil, ErrSessionLocked
		}
		key, err := s.sessionKey(false)
		if errors.Is(err, ErrNoKey) {
			return nil, fmt.Errorf("%w: its key is gone from the keyring", ErrSessionKey)
		} else if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrSessionLocked, err)
		}
		if data, err = open(key, env); err != nil {
			return nil, err
		}
	}
	ad := libgm.NewAuthData()
	if err := json.Unmarshal(data, ad); err != nil {
		return nil, fmt.Errorf("corrupt session file %s: %w", s.Path, err)
	}
	return ad, nil
}

func (s *SessionStore) Save(ad *libgm.AuthData) error {
	if s.ReadOnly {
		return nil
	}
	data, err := json.Marshal(ad)
	if err != nil {
		return err
	}
	if s.Keys != nil {
		key, kerr := s.sessionKey(true)
		switch {
		case kerr == nil:
			if data, err = seal(key, data); err != nil {
				return err
			}
		case s.Storage() == "keyring":
			// It was encrypted and the key can't be had now: keep the file
			// rather than replace it with something weaker or unreadable.
			return fmt.Errorf("%w: %v", ErrSessionLocked, kerr)
		default:
			// No keyring on this system: a plain file, as before.
		}
	}
	if err := os.MkdirAll(filepath.Dir(s.Path), 0o700); err != nil {
		return err
	}
	tmp := s.Path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.Path)
}

func seal(key, plain []byte) ([]byte, error) {
	gcm, err := newGCM(key)
	if err != nil {
		return nil, err
	}
	nonce := make([]byte, gcm.NonceSize())
	if _, err := rand.Read(nonce); err != nil {
		return nil, err
	}
	return json.Marshal(sealed{Version: 1, Nonce: nonce, Data: gcm.Seal(nil, nonce, plain, nil)})
}

func open(key []byte, env *sealed) ([]byte, error) {
	gcm, err := newGCM(key)
	if err != nil {
		return nil, err
	}
	if len(env.Nonce) != gcm.NonceSize() {
		return nil, ErrSessionKey
	}
	plain, err := gcm.Open(nil, env.Nonce, env.Data, nil)
	if err != nil {
		return nil, ErrSessionKey
	}
	return plain, nil
}

func newGCM(key []byte) (cipher.AEAD, error) {
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	return cipher.NewGCM(block)
}

func (s *SessionStore) Delete() error {
	if s.ReadOnly {
		return nil
	}
	err := os.Remove(s.Path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

// ParseCookies accepts either a flat {"NAME": "value"} JSON object or the
// array format exported by browser extensions such as Cookie-Editor
// ([{"name": ..., "value": ..., "domain": ...}]). Only google.com cookies are kept
// from the array format.
func ParseCookies(data []byte) (map[string]string, error) {
	flat := map[string]string{}
	if err := json.Unmarshal(data, &flat); err == nil {
		return requireCookies(flat)
	}
	var list []struct {
		Name   string `json:"name"`
		Value  string `json:"value"`
		Domain string `json:"domain"`
	}
	if err := json.Unmarshal(data, &list); err != nil {
		return nil, fmt.Errorf("cookies must be a JSON object or array of {name,value,domain}: %w", err)
	}
	for _, c := range list {
		d := strings.TrimPrefix(c.Domain, ".")
		if d == "" || d == "google.com" || strings.HasSuffix(d, ".google.com") {
			// Prefer the top-level .google.com value if a name appears twice.
			if _, exists := flat[c.Name]; !exists || d == "google.com" {
				flat[c.Name] = c.Value
			}
		}
	}
	return requireCookies(flat)
}

var requiredCookies = []string{"SID", "HSID", "SSID", "APISID", "SAPISID"}

func requireCookies(c map[string]string) (map[string]string, error) {
	var missing []string
	for _, name := range requiredCookies {
		if c[name] == "" {
			missing = append(missing, name)
		}
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("missing required Google cookies: %s", strings.Join(missing, ", "))
	}
	return c, nil
}

// TrimLog keeps a log file from growing without bound: once it is over max
// bytes, only its last keep bytes stay (from the start of a line). The core's
// debug log is what diagnoses a connection problem after the fact, so it is
// trimmed rather than turned down.
func TrimLog(path string, max, keep int64) error {
	st, err := os.Stat(path)
	if err != nil || st.Size() <= max {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	tail := make([]byte, keep)
	n, err := f.ReadAt(tail, st.Size()-keep)
	if err != nil && n == 0 {
		return err
	}
	tail = tail[:n]
	if i := strings.IndexByte(string(tail), '\n'); i >= 0 {
		tail = tail[i+1:]
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, tail, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
