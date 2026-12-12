package update

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// File is one downloadable build in a release.
type File struct {
	Platform string `json:"platform"` // "linux-x64", "windows-x64", "android-arm64"
	Variant  string `json:"variant"`  // the UI variant ("classic")
	Name     string `json:"name"`     // the release asset's file name
	Size     int64  `json:"size"`
	SHA256   string `json:"sha256"` // lower-case hex
}

// Manifest is update.json: what a release contains.
type Manifest struct {
	Version string `json:"version"` // "0.3.0-alpha.1"
	Build   int    `json:"build"`   // grows with every release; decides what is newer
	Files   []File `json:"files"`
}

// For returns the file for a platform and variant.
func (m *Manifest) For(platform, variant string) (File, bool) {
	for _, f := range m.Files {
		if f.Platform == platform && f.Variant == variant {
			return f, true
		}
	}
	return File{}, false
}

// ErrBadSignature: the manifest wasn't signed with the release key.
var ErrBadSignature = errors.New("the update's signature is not valid")

// Verify checks a manifest's signature (the base64 text of update.json.sig)
// and decodes it. Nothing in an unverified manifest is ever acted on.
func Verify(manifest, sig []byte, pub ed25519.PublicKey) (*Manifest, error) {
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(sig)))
	if err != nil || len(pub) != ed25519.PublicKeySize || !ed25519.Verify(pub, manifest, raw) {
		return nil, ErrBadSignature
	}
	var m Manifest
	if err := json.Unmarshal(manifest, &m); err != nil {
		return nil, fmt.Errorf("update manifest: %w", err)
	}
	if m.Version == "" || m.Build <= 0 {
		return nil, errors.New("update manifest: no version")
	}
	for _, f := range m.Files {
		// A name is used as a file name in the downloads folder.
		if f.Name == "" || strings.ContainsAny(f.Name, `/\`) || f.Name == "." || f.Name == ".." || f.Size <= 0 || len(f.SHA256) != 64 {
			return nil, fmt.Errorf("update manifest: bad entry %q", f.Name)
		}
	}
	return &m, nil
}

// Sign makes update.json and the text of update.json.sig for a release.
func Sign(m *Manifest, priv ed25519.PrivateKey) (manifest, sig []byte, err error) {
	manifest, err = json.MarshalIndent(m, "", "  ")
	if err != nil {
		return nil, nil, err
	}
	manifest = append(manifest, '\n')
	return manifest, []byte(base64.StdEncoding.EncodeToString(ed25519.Sign(priv, manifest)) + "\n"), nil
}
