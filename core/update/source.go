package update

import (
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// Repo is where releases are published.
const Repo = "Kartik-Nagpal/kMessage"

// maxManifest bounds what is read as a manifest or a release list.
const maxManifest = 1 << 20

// Source is where updates come from.
type Source struct {
	// Web is the repository's page (https://github.com/<repo>), API GitHub's
	// API root. Tests point both at a local server.
	Web, API string
	HTTP     *http.Client
	Pub      ed25519.PublicKey
}

// GitHub is the project's release page.
func GitHub() *Source {
	return &Source{
		Web: "https://github.com/" + Repo, API: "https://api.github.com/repos/" + Repo,
		HTTP: &http.Client{Timeout: 30 * time.Second}, Pub: PublicKey(),
	}
}

func (s *Source) get(ctx context.Context, url string, limit int64) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	// Says what is asking, and nothing about who.
	req.Header.Set("User-Agent", "kMessage-updater")
	res, err := s.HTTP.Do(req)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%s: %s", url, res.Status)
	}
	return io.ReadAll(io.LimitReader(res.Body, limit))
}

// Release is a verified manifest and where its files are.
type Release struct {
	Manifest
	// Base is the URL the files' names are appended to.
	Base string
}

func (s *Source) release(ctx context.Context, base string) (*Release, error) {
	manifest, err := s.get(ctx, base+"update.json", maxManifest)
	if err != nil {
		return nil, err
	}
	sig, err := s.get(ctx, base+"update.json.sig", 4096)
	if err != nil {
		return nil, err
	}
	m, err := Verify(manifest, sig, s.Pub)
	if err != nil {
		return nil, err
	}
	return &Release{Manifest: *m, Base: base}, nil
}

// Latest returns the newest release: the latest full release, or (with
// prereleases) the newest of any kind that carries a manifest.
func (s *Source) Latest(ctx context.Context, prereleases bool) (*Release, error) {
	if !prereleases {
		return s.release(ctx, s.Web+"/releases/latest/download/")
	}
	raw, err := s.get(ctx, s.API+"/releases?per_page=10", maxManifest)
	if err != nil {
		return nil, err
	}
	var list []struct {
		Tag    string `json:"tag_name"`
		Draft  bool   `json:"draft"`
		Assets []struct {
			Name string `json:"name"`
		} `json:"assets"`
	}
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil, err
	}
	var best *Release
	for _, r := range list {
		has := false
		for _, a := range r.Assets {
			has = has || a.Name == "update.json"
		}
		if r.Draft || !has || r.Tag == "" {
			continue
		}
		rel, err := s.release(ctx, s.Web+"/releases/download/"+r.Tag+"/")
		if err != nil {
			continue // not signed by us, or incomplete: not a release to offer
		}
		if best == nil || rel.Build > best.Build {
			best = rel
		}
	}
	if best == nil {
		return nil, errors.New("no release with an update manifest")
	}
	return best, nil
}

// Download fetches a release's file for this platform and variant into
// dir and returns its path once its size and hash match the manifest. A
// file already there that matches is used as is; anything else is removed.
func (s *Source) Download(ctx context.Context, r *Release, platform, variant, dir string) (string, error) {
	f, ok := r.For(platform, variant)
	if !ok {
		return "", fmt.Errorf("this release has no %s build of the %s variant", platform, variant)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	path := filepath.Join(dir, f.Name)
	if matches(path, f) == nil {
		return path, nil
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, r.Base+f.Name, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "kMessage-updater")
	client := *s.HTTP
	client.Timeout = 0 // a large file on a slow line: bounded by ctx instead
	res, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return "", fmt.Errorf("%s: %s", f.Name, res.Status)
	}
	part := path + ".part"
	out, err := os.OpenFile(part, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return "", err
	}
	// One byte more than promised is enough to know it is the wrong file.
	_, err = io.Copy(out, io.LimitReader(res.Body, f.Size+1))
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = matches(part, f)
	}
	if err != nil {
		os.Remove(part)
		return "", err
	}
	if err := os.Rename(part, path); err != nil {
		os.Remove(part)
		return "", err
	}
	return path, nil
}

// ErrCorrupt: a downloaded file isn't the one the manifest describes.
var ErrCorrupt = errors.New("the downloaded update doesn't match its signature")

// matches checks a file's size and hash against the manifest.
func matches(path string, f File) error {
	in, err := os.Open(path)
	if err != nil {
		return err
	}
	defer in.Close()
	h := sha256.New()
	n, err := io.Copy(h, in)
	if err != nil {
		return err
	}
	if n != f.Size || hex.EncodeToString(h.Sum(nil)) != f.SHA256 {
		return ErrCorrupt
	}
	return nil
}

// Describe makes a manifest entry for a file (for signing a release).
func Describe(path, platform, variant string) (File, error) {
	in, err := os.Open(path)
	if err != nil {
		return File{}, err
	}
	defer in.Close()
	h := sha256.New()
	n, err := io.Copy(h, in)
	if err != nil {
		return File{}, err
	}
	return File{Platform: platform, Variant: variant, Name: filepath.Base(path), Size: n, SHA256: hex.EncodeToString(h.Sum(nil))}, nil
}
