package update_test

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"fmt"
	"kmessage/core/update"
	"kmessage/core/update/updatetest"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

var ctx = context.Background()

func TestCheckDownloadAndVerify(t *testing.T) {
	s, src := updatetest.New(t)
	s.Publish("v0.3.0", "0.3.0", 12, true, map[string]string{
		"linux-x64:classic:kMessage-0.3.0-linux-x64.tar.gz": "the linux build",
		"android-arm64:classic:kMessage-0.3.0.apk":          "the android build",
	})
	rel, err := src.Latest(ctx, false)
	if err != nil {
		t.Fatal(err)
	}
	if rel.Version != "0.3.0" || rel.Build != 12 || len(rel.Files) != 2 {
		t.Fatalf("%+v", rel)
	}
	if s.Agent != "kMessage-updater" {
		t.Fatalf("user agent %q", s.Agent)
	}
	dir := t.TempDir()
	path, err := src.Download(ctx, rel, "linux-x64", "classic", dir)
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != "the linux build" || filepath.Base(path) != "kMessage-0.3.0-linux-x64.tar.gz" {
		t.Fatalf("%s: %q", path, got)
	}
	// Already here and intact: not fetched again.
	before := s.Hits["/releases/latest/download/kMessage-0.3.0-linux-x64.tar.gz"]
	if _, err := src.Download(ctx, rel, "linux-x64", "classic", dir); err != nil {
		t.Fatal(err)
	}
	if s.Hits["/releases/latest/download/kMessage-0.3.0-linux-x64.tar.gz"] != before {
		t.Fatal("downloaded a file that was already here")
	}
	// A build this release doesn't have.
	if _, err := src.Download(ctx, rel, "windows-x64", "classic", dir); err == nil {
		t.Fatal("no windows build in this release")
	}
	if _, err := src.Download(ctx, rel, "linux-x64", "other-look", dir); err == nil {
		t.Fatal("no such variant in this release")
	}
}

func TestATamperedFileIsRefused(t *testing.T) {
	s, src := updatetest.New(t)
	s.Publish("v0.3.0", "0.3.0", 12, true, map[string]string{"linux-x64:classic:app.tar.gz": "the real build"})
	rel, err := src.Latest(ctx, false)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for _, evil := range []string{"the evil build", "the real build plus a little extra", "short"} {
		s.Files["/releases/latest/download/app.tar.gz"] = []byte(evil)
		if _, err := src.Download(ctx, rel, "linux-x64", "classic", dir); !errors.Is(err, update.ErrCorrupt) {
			t.Fatalf("%q: got %v", evil, err)
		}
		if entries, _ := os.ReadDir(dir); len(entries) != 0 {
			t.Fatalf("%q: left %d files behind", evil, len(entries))
		}
	}
	// A damaged copy from an earlier attempt is replaced, not trusted.
	os.WriteFile(filepath.Join(dir, "app.tar.gz"), []byte("half a download"), 0o600)
	s.Files["/releases/latest/download/app.tar.gz"] = []byte("the real build")
	path, err := src.Download(ctx, rel, "linux-x64", "classic", dir)
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != "the real build" {
		t.Fatalf("%q", got)
	}
}

func TestAManifestNotSignedByTheReleaseKeyIsIgnored(t *testing.T) {
	s, src := updatetest.New(t)
	s.Publish("v0.3.0", "0.3.0", 12, true, map[string]string{"linux-x64:classic:app.tar.gz": "x"})
	// Someone else's key.
	_, other, _ := ed25519.GenerateKey(rand.Reader)
	manifest, sig, _ := update.Sign(&update.Manifest{Version: "9.9.9", Build: 999, Files: []update.File{{Platform: "linux-x64", Variant: "classic", Name: "app.tar.gz", Size: 1, SHA256: strings.Repeat("a", 64)}}}, other)
	s.Files["/releases/latest/download/update.json"], s.Files["/releases/latest/download/update.json.sig"] = manifest, sig
	if _, err := src.Latest(ctx, false); !errors.Is(err, update.ErrBadSignature) {
		t.Fatalf("got %v", err)
	}
	// The real manifest, edited after signing.
	good := s.Files["/releases/download/v0.3.0/update.json"]
	s.Files["/releases/latest/download/update.json"] = bytes.Replace(good, []byte(`"build": 12`), []byte(`"build": 13`), 1)
	s.Files["/releases/latest/download/update.json.sig"] = s.Files["/releases/download/v0.3.0/update.json.sig"]
	if _, err := src.Latest(ctx, false); !errors.Is(err, update.ErrBadSignature) {
		t.Fatalf("edited manifest: %v", err)
	}
	// No signature at all, or nothing published: no update, no panic.
	delete(s.Files, "/releases/latest/download/update.json.sig")
	if _, err := src.Latest(ctx, false); err == nil {
		t.Fatal("accepted an unsigned manifest")
	}
	// A manifest that names a file outside the downloads folder.
	for _, name := range []string{"../evil", "a/b", `a\b`, ".."} {
		m, sg, _ := update.Sign(&update.Manifest{Version: "1", Build: 1, Files: []update.File{{Platform: "p", Variant: "v", Name: name, Size: 1, SHA256: strings.Repeat("a", 64)}}}, s.Priv)
		if _, err := update.Verify(m, sg, src.Pub); err == nil {
			t.Fatalf("accepted a file named %q", name)
		}
	}
}

func TestPreReleasesAreOnlyOfferedWhenAskedFor(t *testing.T) {
	s, src := updatetest.New(t)
	s.Publish("v0.3.0", "0.3.0", 12, true, map[string]string{"linux-x64:classic:a.tar.gz": "stable"})
	s.Publish("v0.4.0-beta.1", "0.4.0-beta.1", 14, false, map[string]string{"linux-x64:classic:b.tar.gz": "beta"})
	// A release in the list that isn't ours (no valid manifest) is skipped.
	s.List = append([]map[string]any{{"tag_name": "v9", "draft": false, "assets": []map[string]string{{"name": "update.json"}}}}, s.List...)
	s.List = append([]map[string]any{{"tag_name": "v10-draft", "draft": true, "assets": []map[string]string{{"name": "update.json"}}}}, s.List...)
	rel, err := src.Latest(ctx, false)
	if err != nil || rel.Build != 12 {
		t.Fatalf("stable channel: %+v %v", rel, err)
	}
	rel, err = src.Latest(ctx, true)
	if err != nil || rel.Build != 14 || rel.Version != "0.4.0-beta.1" {
		t.Fatalf("with pre-releases: %+v %v", rel, err)
	}
	path, err := src.Download(ctx, rel, "linux-x64", "classic", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != "beta" {
		t.Fatalf("%q", got)
	}
}

// ---- swapping the new build in ----

func tarball(t *testing.T, files map[string]string, links map[string]string) string {
	t.Helper()
	var buf bytes.Buffer
	gz := gzip.NewWriter(&buf)
	tw := tar.NewWriter(gz)
	for name, body := range files {
		tw.WriteHeader(&tar.Header{Name: name, Mode: 0o755, Size: int64(len(body)), Typeflag: tar.TypeReg})
		tw.Write([]byte(body))
	}
	for name, to := range links {
		tw.WriteHeader(&tar.Header{Name: name, Linkname: to, Typeflag: tar.TypeSymlink})
	}
	tw.Close()
	gz.Close()
	path := filepath.Join(t.TempDir(), "app.tar.gz")
	os.WriteFile(path, buf.Bytes(), 0o600)
	return path
}

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		return "<" + err.Error() + ">"
	}
	return string(b)
}

func TestLinuxSwap(t *testing.T) {
	if runtime.GOOS == "windows" {
		// The Linux install is replaced while its program is running, which
		// Linux allows for a folder with open files and Windows doesn't
		// (Windows has its own way: see swap_windows_test.go).
		t.Skip("the Linux swap, on Linux")
	}
	dest := filepath.Join(t.TempDir(), "kmessage")
	os.MkdirAll(filepath.Join(dest, "lib"), 0o755)
	os.WriteFile(filepath.Join(dest, "kmessage"), []byte("old program"), 0o755)
	os.WriteFile(filepath.Join(dest, "lib", "gone-in-new.so"), []byte("old lib"), 0o644)
	running, _ := os.Open(filepath.Join(dest, "kmessage")) // the program that is running
	defer running.Close()

	pkg := tarball(t, map[string]string{
		"kMessage-0.3.1-linux-x64/kmessage":        "new program",
		"kMessage-0.3.1-linux-x64/lib/libkcore.so": "new core",
		"kMessage-0.3.1-linux-x64/install.sh":      "#!/bin/sh",
	}, map[string]string{"kMessage-0.3.1-linux-x64/lib/libfoo.so": "libfoo.so.1"})
	if err := update.ApplyLinux(pkg, dest); err != nil {
		t.Fatal(err)
	}
	if got := read(t, filepath.Join(dest, "kmessage")); got != "new program" {
		t.Fatalf("program: %s", got)
	}
	if got := read(t, filepath.Join(dest, "lib", "libkcore.so")); got != "new core" {
		t.Fatalf("core: %s", got)
	}
	if _, err := os.Stat(filepath.Join(dest, "lib", "gone-in-new.so")); err == nil {
		t.Fatal("a file the new version doesn't have was kept")
	}
	if _, err := os.Stat(filepath.Join(dest, "install.sh")); err == nil {
		t.Fatal("the installer script was installed")
	}
	if to, _ := os.Readlink(filepath.Join(dest, "lib", "libfoo.so")); to != "libfoo.so.1" {
		t.Fatalf("link: %q", to)
	}
	if st, _ := os.Stat(filepath.Join(dest, "kmessage")); st.Mode().Perm()&0o100 == 0 {
		t.Fatal("the program isn't executable")
	}
	for _, leftover := range []string{dest + ".new", dest + ".old"} {
		if _, err := os.Stat(leftover); err == nil {
			t.Fatalf("%s left behind", leftover)
		}
	}
	// The running program still reads its own (old) file.
	buf := make([]byte, 11)
	running.ReadAt(buf, 0)
	if string(buf) != "old program" {
		t.Fatalf("the running program's file changed under it: %q", buf)
	}
}

func TestABadPackageLeavesTheInstalledAppAlone(t *testing.T) {
	for name, pkg := range map[string]string{
		"not kMessage":        tarball(t, map[string]string{"x/readme.txt": "hi"}, nil),
		"a file outside":      tarball(t, map[string]string{"x/kmessage": "new", "x/../../evil": "boo"}, nil),
		"a link out":          tarball(t, map[string]string{"x/kmessage": "new"}, map[string]string{"x/lib/passwd": "/etc/passwd"}),
		"a link climbing out": tarball(t, map[string]string{"x/kmessage": "new"}, map[string]string{"x/lib/up": "../../../etc"}),
		"not an archive": func() string {
			p := filepath.Join(t.TempDir(), "junk")
			os.WriteFile(p, []byte("junk"), 0o600)
			return p
		}(),
	} {
		root := t.TempDir()
		dest := filepath.Join(root, "kmessage")
		os.MkdirAll(dest, 0o755)
		os.WriteFile(filepath.Join(dest, "kmessage"), []byte("old program"), 0o755)
		if err := update.ApplyLinux(pkg, dest); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if got := read(t, filepath.Join(dest, "kmessage")); got != "old program" {
			t.Errorf("%s: the installed app was touched: %s", name, got)
		}
		if _, err := os.Stat(filepath.Join(root, "evil")); err == nil {
			t.Errorf("%s: wrote outside the install folder", name)
		}
		if _, err := os.Stat(dest + ".new"); err == nil {
			t.Errorf("%s: left a half-unpacked copy", name)
		}
	}
}

func zipFile(t *testing.T, files map[string]string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "app.zip")
	f, _ := os.Create(path)
	zw := zip.NewWriter(f)
	for name, body := range files {
		w, _ := zw.Create(name)
		w.Write([]byte(body))
	}
	zw.Close()
	f.Close()
	return path
}

// Windows won't overwrite a running program, but lets it be renamed (see
// swap_windows_test.go, which CI runs on Windows): files in the way are
// moved aside and removed at the next start.
func TestWindowsSwap(t *testing.T) {
	dest := filepath.Join(t.TempDir(), "kMessage")
	os.MkdirAll(filepath.Join(dest, "data"), 0o755)
	os.WriteFile(filepath.Join(dest, "kmessage.exe"), []byte("old program"), 0o755)
	os.WriteFile(filepath.Join(dest, "kcore.dll"), []byte("old core"), 0o755)
	os.WriteFile(filepath.Join(dest, "data", "asset.bin"), []byte("old asset"), 0o644)
	pkg := zipFile(t, map[string]string{
		"kMessage-0.3.1-windows-x64/kmessage.exe":   "new program",
		"kMessage-0.3.1-windows-x64/kcore.dll":      "new core",
		"kMessage-0.3.1-windows-x64/data/asset.bin": "new asset",
		"kMessage-0.3.1-windows-x64/data/new.bin":   "added",
		"kMessage-0.3.1-windows-x64/install.ps1":    "# installer",
	})
	if err := update.ApplyWindows(pkg, dest); err != nil {
		t.Fatal(err)
	}
	for file, want := range map[string]string{"kmessage.exe": "new program", "kcore.dll": "new core", "data/asset.bin": "new asset", "data/new.bin": "added"} {
		if got := read(t, filepath.Join(dest, file)); got != want {
			t.Fatalf("%s: %s", file, got)
		}
	}
	// The old files are still there under other names (the running program
	// has them open), until the next start.
	old, _ := filepath.Glob(filepath.Join(dest, "*.old-*"))
	if len(old) != 2 {
		t.Fatalf("moved aside: %v", old)
	}
	if _, err := os.Stat(filepath.Join(dest, "install.ps1")); err == nil {
		t.Fatal("the installer script was installed")
	}
	update.CleanLeftovers(dest)
	old, _ = filepath.Glob(filepath.Join(dest, "*.old-*"))
	deep, _ := filepath.Glob(filepath.Join(dest, "data", "*.old-*"))
	if len(old)+len(deep) != 0 {
		t.Fatalf("leftovers after cleaning: %v %v", old, deep)
	}
	if err := update.ApplyWindows(zipFile(t, map[string]string{"x/readme.txt": "hi"}), dest); err == nil {
		t.Fatal("accepted a package without kMessage in it")
	}
	if got := read(t, filepath.Join(dest, "kmessage.exe")); got != "new program" {
		t.Fatalf("a bad package touched the installed app: %s", got)
	}
}

func TestTheBuiltInKeyIsAKey(t *testing.T) {
	if len(update.PublicKey()) != ed25519.PublicKeySize {
		t.Fatal("core/update/key.go holds no valid public key: no release could be verified")
	}
	if fmt.Sprint(update.Platform()) == "" {
		t.Fatal("no platform name")
	}
}
