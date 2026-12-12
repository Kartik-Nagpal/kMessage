// Package updatetest is a stand-in for the project's GitHub releases, for
// tests of the updater and of the engine's use of it.
package updatetest

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"kmessage/core/update"
)

// Site is a fake release page.
type Site struct {
	t    *testing.T
	srv  *httptest.Server
	Priv ed25519.PrivateKey
	// Files maps a URL path to its content; change it to tamper.
	Files map[string][]byte
	// List is the releases list (for pre-releases), newest first.
	List  []map[string]any
	Hits  map[string]int
	Agent string
}

// New starts a site and returns it with a Source that reads from it.
func New(t *testing.T) (*Site, *update.Source) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	s := &Site{t: t, Priv: priv, Files: map[string][]byte{}, Hits: map[string]int{}}
	s.srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s.Hits[r.URL.Path]++
		s.Agent = r.Header.Get("User-Agent")
		if r.URL.Path == "/api/releases" {
			json.NewEncoder(w).Encode(s.List)
			return
		}
		b, ok := s.Files[r.URL.Path]
		if !ok {
			http.NotFound(w, r)
			return
		}
		w.Write(b)
	}))
	t.Cleanup(s.srv.Close)
	return s, &update.Source{Web: s.srv.URL, API: s.srv.URL + "/api", HTTP: s.srv.Client(), Pub: pub}
}

// Publish puts a release on the site: under releases/download/<tag>, in
// the list, and (latest) as the latest full release. content maps
// "platform:variant:file name" to the file's content.
func (s *Site) Publish(tag, version string, build int, latest bool, content map[string]string) {
	base := "/releases/download/" + tag + "/"
	m := &update.Manifest{Version: version, Build: build}
	for spec, body := range content {
		p := strings.Split(spec, ":")
		sum := sha256.Sum256([]byte(body))
		m.Files = append(m.Files, update.File{Platform: p[0], Variant: p[1], Name: p[2], Size: int64(len(body)), SHA256: hex.EncodeToString(sum[:])})
		s.Files[base+p[2]] = []byte(body)
		if latest {
			s.Files["/releases/latest/download/"+p[2]] = []byte(body)
		}
	}
	manifest, sig, err := update.Sign(m, s.Priv)
	if err != nil {
		s.t.Fatal(err)
	}
	s.Files[base+"update.json"], s.Files[base+"update.json.sig"] = manifest, sig
	if latest {
		s.Files["/releases/latest/download/update.json"], s.Files["/releases/latest/download/update.json.sig"] = manifest, sig
	}
	s.List = append([]map[string]any{{"tag_name": tag, "draft": false, "assets": []map[string]string{{"name": "update.json"}}}}, s.List...)
}
