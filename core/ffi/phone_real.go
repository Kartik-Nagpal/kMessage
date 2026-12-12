//go:build !kcoretest

package main

import (
	"encoding/json"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/gm"
)

const fakePhone = false

func dataDirFor(dir string) string { return dir }

// newPhone is the connection to Google Messages.
func newPhone(dataDir string, log zerolog.Logger) gm.Client {
	core := gm.New(dataDir, log)
	// Desktop: the session file is encrypted with a key in the system
	// keyring. (Nil on Android, where the app hands over a key unwrapped by
	// the Android Keystore when it opens the engine.)
	core.Store.Keys = gm.OSKeySource(dataDir)
	return core
}

func control(string, json.RawMessage) (api.Response, bool) { return api.Response{}, false }
