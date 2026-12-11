//go:build (linux && !android) || windows

package kcore

import (
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"path/filepath"

	"github.com/zalando/go-keyring"
)

// osKeyring keeps the session key in the desktop's keyring: the Secret
// Service on Linux (GNOME Keyring, KWallet), Credential Manager on Windows.
type osKeyring struct{ account string }

const keyringService = "kMessage"

// OSKeySource is the system keyring's key for the session in dataDir (each
// data folder has its own).
func OSKeySource(dataDir string) KeySource {
	abs, err := filepath.Abs(dataDir)
	if err != nil {
		abs = dataDir
	}
	return osKeyring{account: "session key: " + abs}
}

func (k osKeyring) Key(create bool) ([]byte, error) {
	stored, err := keyring.Get(keyringService, k.account)
	if err == nil {
		key, derr := base64.StdEncoding.DecodeString(stored)
		if derr != nil || len(key) != 32 {
			return nil, fmt.Errorf("keyring entry for kMessage is damaged")
		}
		return key, nil
	}
	if !errors.Is(err, keyring.ErrNotFound) {
		return nil, err // no keyring, or it is locked / not running
	}
	if !create {
		return nil, ErrNoKey
	}
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	if err := keyring.Set(keyringService, k.account, base64.StdEncoding.EncodeToString(key)); err != nil {
		return nil, err
	}
	return key, nil
}
