// updatesign makes and signs a release's update manifest. release.sh runs
// it; the private key it uses stays on the release machine.
//
//	updatesign keygen KEYFILE
//	    makes a key pair: the private key goes to KEYFILE (only you can
//	    read it), the public key is printed, to go in core/update/key.go
//	updatesign sign -key KEYFILE -version 0.3.0 -build 12 -out DIR platform:variant:FILE...
//	    writes DIR/update.json and DIR/update.json.sig describing the files
//	updatesign verify DIR
//	    checks DIR/update.json against its signature with the public key in
//	    this build, and the files beside it against the manifest
package main

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"kmessage/core/update"
)

func die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, "updatesign: "+format+"\n", a...)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 2 {
		die("usage: updatesign keygen|sign|verify … (see the file's header)")
	}
	switch os.Args[1] {
	case "keygen":
		if len(os.Args) != 3 {
			die("usage: updatesign keygen KEYFILE")
		}
		path := os.Args[2]
		if _, err := os.Stat(path); err == nil {
			die("%s already exists: losing a key in use would strand every installed copy", path)
		}
		pub, priv, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			die("%v", err)
		}
		if err := os.WriteFile(path, []byte(base64.StdEncoding.EncodeToString(priv.Seed())+"\n"), 0o600); err != nil {
			die("%v", err)
		}
		fmt.Println(base64.StdEncoding.EncodeToString(pub))
	case "sign":
		fs := flag.NewFlagSet("sign", flag.ExitOnError)
		key := fs.String("key", "", "the private key file")
		version := fs.String("version", "", "the release's version, e.g. 0.3.0-alpha.1")
		build := fs.Int("build", 0, "the release's build number")
		out := fs.String("out", ".", "where to write update.json and update.json.sig")
		_ = fs.Parse(os.Args[2:])
		if *key == "" || *version == "" || *build <= 0 || fs.NArg() == 0 {
			die("usage: updatesign sign -key KEYFILE -version V -build N -out DIR platform:variant:FILE...")
		}
		raw, err := os.ReadFile(*key)
		if err != nil {
			die("%v", err)
		}
		seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(raw)))
		if err != nil || len(seed) != ed25519.SeedSize {
			die("%s is not an update key", *key)
		}
		priv := ed25519.NewKeyFromSeed(seed)
		if !priv.Public().(ed25519.PublicKey).Equal(update.PublicKey()) {
			die("this key doesn't match the public key built into kMessage (core/update/key.go): installed copies would refuse the release")
		}
		m := &update.Manifest{Version: *version, Build: *build}
		for _, arg := range fs.Args() {
			parts := strings.SplitN(arg, ":", 3)
			if len(parts) != 3 {
				die("expected platform:variant:FILE, got %q", arg)
			}
			f, err := update.Describe(parts[2], parts[0], parts[1])
			if err != nil {
				die("%v", err)
			}
			m.Files = append(m.Files, f)
		}
		manifest, sig, err := update.Sign(m, priv)
		if err != nil {
			die("%v", err)
		}
		if err := os.WriteFile(filepath.Join(*out, "update.json"), manifest, 0o644); err != nil {
			die("%v", err)
		}
		if err := os.WriteFile(filepath.Join(*out, "update.json.sig"), sig, 0o644); err != nil {
			die("%v", err)
		}
		fmt.Printf("signed %s (build %d), %d files\n", m.Version, m.Build, len(m.Files))
	case "verify":
		if len(os.Args) != 3 {
			die("usage: updatesign verify DIR")
		}
		dir := os.Args[2]
		manifest, err := os.ReadFile(filepath.Join(dir, "update.json"))
		if err != nil {
			die("%v", err)
		}
		sig, err := os.ReadFile(filepath.Join(dir, "update.json.sig"))
		if err != nil {
			die("%v", err)
		}
		m, err := update.Verify(manifest, sig, update.PublicKey())
		if err != nil {
			die("%v", err)
		}
		for _, f := range m.Files {
			got, err := update.Describe(filepath.Join(dir, f.Name), f.Platform, f.Variant)
			if err != nil {
				die("%v", err)
			}
			if got.Size != f.Size || got.SHA256 != f.SHA256 {
				die("%s doesn't match the manifest", f.Name)
			}
		}
		fmt.Printf("ok: %s (build %d), %d files\n", m.Version, m.Build, len(m.Files))
	default:
		die("unknown command %q", os.Args[1])
	}
}
