package engine

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/gm/gmfake"
	"kmessage/core/update/updatetest"
)

// A release tarball as release.sh makes it: one folder with the app in it.
func linuxPackage(program string) string {
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, body := range map[string]string{"kMessage-linux-x64/kmessage": program, "kMessage-linux-x64/install.sh": "#!/bin/sh"} {
		tw.WriteHeader(&tar.Header{Name: name, Mode: 0o755, Size: int64(len(body)), Typeflag: tar.TypeReg})
		tw.Write([]byte(body))
	}
	tw.Close()
	gz.Close()
	return buf.String()
}

type updateRig struct {
	e       *Engine
	site    *updatetest.Site
	install string // the installed app's folder
	q       *api.Queue
}

// updating starts an unpaired engine that is build `build` of the app,
// installed (or not) in a folder of its own, with a release site to ask.
func updating(t *testing.T, build int, installed bool) *updateRig {
	t.Helper()
	return updatingAs(t, "0.3.0", build, installed)
}

func updatingAs(t *testing.T, version string, build int, installed bool) *updateRig {
	t.Helper()
	site, src := updatetest.New(t)
	r := &updateRig{site: site, install: filepath.Join(t.TempDir(), "kmessage"), q: api.NewQueue()}
	ok(t, os.MkdirAll(r.install, 0o755))
	ok(t, os.WriteFile(filepath.Join(r.install, "kmessage"), []byte("old program"), 0o755))
	phone := gmfake.New()
	phone.Session = false
	r.e = New(Options{
		Dir: t.TempDir(), Phone: phone, Queue: r.q, Log: zerolog.Nop(), Desktop: true, Updates: src, Platform: "linux-x64",
		InstallDir: func() (string, bool, string) {
			if !installed {
				return "", false, "This copy wasn't installed with kMessage's installer."
			}
			return r.install, true, ""
		},
	})
	_, err := r.e.Open(bg, api.OpenParams{AppVersion: version, AppBuild: build, Variant: "classic"})
	ok(t, err)
	t.Cleanup(r.e.Shutdown)
	return r
}

func (r *updateRig) program() string {
	b, _ := os.ReadFile(filepath.Join(r.install, "kmessage"))
	return string(b)
}

func TestAnUpdateIsFoundDownloadedAndInstalledOnRequest(t *testing.T) {
	r := updating(t, 12, true)
	r.site.Publish("v0.3.1", "0.3.1", 13, true, map[string]string{
		"linux-x64:classic:kMessage-0.3.1-linux-x64.tar.gz":     linuxPackage("new program"),
		"linux-x64:other:kMessage-0.3.1-other-linux-x64.tar.gz": linuxPackage("another look"),
	})
	info, err := r.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	if info.Current != "0.3.0" || info.Variant != "classic" || info.Available != "0.3.1" || !info.Downloaded || info.Unsupported != "" {
		t.Fatalf("%+v", info)
	}
	if filepath.Base(info.FilePath) != "kMessage-0.3.1-linux-x64.tar.gz" || filepath.Dir(info.FilePath) != r.e.updatesDir() {
		t.Fatalf("downloaded to %s", info.FilePath)
	}
	eq(t, "what the app is told", r.e.Status().Update, info)
	// Nothing is replaced until asked.
	eq(t, "installed before applying", r.program(), "old program")
	_, err = r.e.applyUpdate(bg, api.None{})
	ok(t, err)
	// A user stays on their UI variant.
	eq(t, "installed", r.program(), "new program")
	if _, err := os.Stat(r.e.updatesDir()); err == nil {
		t.Fatal("the downloaded file was left behind")
	}
}

func TestNothingOlderOrEqualIsEverOffered(t *testing.T) {
	r := updating(t, 12, true)
	for _, build := range []int{12, 5} {
		r.site.Files = map[string][]byte{}
		r.site.Publish("v", "0.2.9", build, true, map[string]string{"linux-x64:classic:app.tar.gz": linuxPackage("an older program")})
		info, err := r.e.checkForUpdate(bg, api.None{})
		ok(t, err)
		if info.Available != "" || info.Downloaded {
			t.Fatalf("build %d offered to build 12: %+v", build, info)
		}
	}
	if _, err := r.e.applyUpdate(bg, api.None{}); api.CodeOf(err) != api.ErrNotFound {
		t.Fatalf("applying with nothing downloaded: %v", err)
	}
	eq(t, "installed", r.program(), "old program")
}

func TestATamperedUpdateIsRefusedAndNothingChanges(t *testing.T) {
	r := updating(t, 12, true)
	r.site.Publish("v0.3.1", "0.3.1", 13, true, map[string]string{"linux-x64:classic:app.tar.gz": linuxPackage("new program")})
	r.site.Files["/releases/latest/download/app.tar.gz"] = []byte(linuxPackage("evil program"))
	info, err := r.e.checkForUpdate(bg, api.None{})
	if api.CodeOf(err) != api.ErrRefused || info.Downloaded {
		t.Fatalf("%+v, %v", info, err)
	}
	if _, err := r.e.applyUpdate(bg, api.None{}); err == nil {
		t.Fatal("applied an update that wasn't verified")
	}
	eq(t, "installed", r.program(), "old program")
	// A manifest signed by someone else: as if there were no release.
	r.site.Files["/releases/latest/download/update.json.sig"] = []byte("AAAA")
	if _, err := r.e.checkForUpdate(bg, api.None{}); api.CodeOf(err) != api.ErrNotConnected {
		t.Fatalf("bad signature: %v", err)
	}
	eq(t, "installed", r.program(), "old program")
}

func TestACopyThatWasNotInstalledSaysSoInsteadOfUpdating(t *testing.T) {
	r := updating(t, 12, false)
	r.site.Publish("v0.3.1", "0.3.1", 13, true, map[string]string{"linux-x64:classic:app.tar.gz": linuxPackage("new program")})
	info, err := r.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	if info.Available != "0.3.1" || info.Downloaded || !strings.Contains(info.Unsupported, "installer") {
		t.Fatalf("%+v", info)
	}
	eq(t, "downloads", r.site.Hits["/releases/latest/download/app.tar.gz"], 0)
	if _, err := r.e.applyUpdate(bg, api.None{}); err == nil {
		t.Fatal("applied")
	}
	// A development build doesn't even ask.
	dev := updating(t, 0, true)
	dev.site.Publish("v0.3.1", "0.3.1", 13, true, map[string]string{"linux-x64:classic:app.tar.gz": linuxPackage("new program")})
	info, err = dev.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	if info.Available != "" || info.Unsupported == "" || len(dev.site.Hits) != 0 {
		t.Fatalf("%+v, requests %v", info, dev.site.Hits)
	}
}

func TestPreReleasesFollowTheSetting(t *testing.T) {
	r := updating(t, 12, true)
	r.site.Publish("v0.4.0-beta.1", "0.4.0-beta.1", 14, false, map[string]string{"linux-x64:classic:beta.tar.gz": linuxPackage("beta program")})
	r.site.Publish("v0.3.1", "0.3.1", 13, true, map[string]string{"linux-x64:classic:app.tar.gz": linuxPackage("new program")})
	info, err := r.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	eq(t, "by default", info.Available, "0.3.1")
	s := defaultSettings()
	s.IncludePrereleases = true
	_, err = r.e.setSettings(bg, s)
	ok(t, err)
	info, err = r.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	eq(t, "with pre-releases", info.Available, "0.4.0-beta.1")
}

func TestAPreReleaseFollowsPreReleasesWithoutBeingTold(t *testing.T) {
	r := updatingAs(t, "0.3.0-alpha.1", 7, true)
	r.site.Publish("v0.3.0-alpha.2", "0.3.0-alpha.2", 8, false, map[string]string{"linux-x64:classic:a2.tar.gz": linuxPackage("alpha 2")})
	info, err := r.e.checkForUpdate(bg, api.None{})
	ok(t, err)
	eq(t, "offered", info.Available, "0.3.0-alpha.2")
}
