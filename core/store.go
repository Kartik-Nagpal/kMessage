package kcore

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
)

// DefaultDataDir returns $XDG_DATA_HOME/kmessage (or the OS equivalent).
func DefaultDataDir() string {
	if dir := os.Getenv("KMESSAGE_DATA_DIR"); dir != "" {
		return dir
	}
	if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
		return filepath.Join(xdg, "kmessage")
	}
	if runtime.GOOS == "windows" {
		if dir, err := os.UserConfigDir(); err == nil { // %AppData%
			return filepath.Join(dir, "kMessage")
		}
	}
	if home, err := os.UserHomeDir(); err == nil {
		return filepath.Join(home, ".local", "share", "kmessage")
	}
	return "kmessage-data"
}

// SessionStore persists libgm AuthData (keys, tachyon token, Google cookies).
// TODO(phase1): move secrets into the OS keyring; for now a 0600 file.
type SessionStore struct {
	Path string
}

func NewSessionStore(dataDir string) *SessionStore {
	return &SessionStore{Path: filepath.Join(dataDir, "session.json")}
}

var ErrNoSession = errors.New("no saved session; run pairing first")

func (s *SessionStore) Load() (*libgm.AuthData, error) {
	data, err := os.ReadFile(s.Path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, ErrNoSession
	} else if err != nil {
		return nil, err
	}
	ad := libgm.NewAuthData()
	if err := json.Unmarshal(data, ad); err != nil {
		return nil, fmt.Errorf("corrupt session file %s: %w", s.Path, err)
	}
	return ad, nil
}

func (s *SessionStore) Save(ad *libgm.AuthData) error {
	data, err := json.MarshalIndent(ad, "", "  ")
	if err != nil {
		return err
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

func (s *SessionStore) Delete() error {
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
