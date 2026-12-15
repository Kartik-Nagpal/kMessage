package update

import (
	"archive/tar"
	"archive/zip"
	"compress/gzip"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

// Platform names the build this program is, as release files are labelled.
func Platform() string {
	arch := map[string]string{"amd64": "x64", "arm64": "arm64"}[runtime.GOARCH]
	if arch == "" {
		arch = runtime.GOARCH
	}
	return runtime.GOOS + "-" + arch
}

// InstallDir is where the installed copy of kMessage lives, if the running
// program is that copy. A copy run from a build folder (or unpacked
// somewhere by hand) is not replaced in place: ok is false, and why says so.
func InstallDir() (dir string, ok bool, why string) {
	exe, err := os.Executable()
	if err != nil {
		return "", false, "kMessage can't tell where it is installed."
	}
	if real, err := filepath.EvalSymlinks(exe); err == nil {
		exe = real
	}
	var want string
	switch runtime.GOOS {
	case "linux":
		home, _ := os.UserHomeDir()
		want = filepath.Join(home, ".local", "lib", "kmessage")
	case "windows":
		want = filepath.Join(os.Getenv("LOCALAPPDATA"), "Programs", "kMessage")
	default:
		return "", false, ""
	}
	if !strings.EqualFold(filepath.Clean(filepath.Dir(exe)), filepath.Clean(want)) {
		return "", false, "This copy wasn't installed with kMessage's installer, so it can't update itself. Install it from the release once, and updates will follow."
	}
	return want, true, ""
}

// inside joins name onto dir, refusing names that would leave dir.
func inside(dir, name string) (string, error) {
	p := filepath.Join(dir, filepath.FromSlash(name))
	if rel, err := filepath.Rel(dir, p); err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) || filepath.IsAbs(name) {
		return "", fmt.Errorf("the update contains a file outside its folder: %q", name)
	}
	return p, nil
}

// stripTop removes an archive entry's first folder (releases are packed as
// one folder). It returns "" for the folder itself and for the installer
// script, which isn't part of the installed app.
func stripTop(name string) string {
	name = strings.TrimPrefix(filepath.ToSlash(name), "./")
	i := strings.IndexByte(name, '/')
	if i < 0 {
		return ""
	}
	rest := strings.Trim(name[i+1:], "/")
	if rest == "install.sh" || rest == "install.ps1" {
		return ""
	}
	return rest
}

// ApplyLinux replaces the installed app at dest with the content of a
// release tarball. The new copy is unpacked beside the old one and the two
// are swapped, so a failure part-way leaves the old one in place. The
// program that is running keeps running from the old files until it exits.
func ApplyLinux(tarball, dest string) error {
	fresh := dest + ".new"
	if err := os.RemoveAll(fresh); err != nil {
		return err
	}
	if err := untar(tarball, fresh); err != nil {
		os.RemoveAll(fresh)
		return err
	}
	if _, err := os.Stat(filepath.Join(fresh, "kmessage")); err != nil {
		os.RemoveAll(fresh)
		return errors.New("the update doesn't contain kMessage")
	}
	old := dest + ".old"
	if err := os.RemoveAll(old); err != nil {
		return err
	}
	if err := os.Rename(dest, old); err != nil && !errors.Is(err, fs.ErrNotExist) {
		os.RemoveAll(fresh)
		return err
	}
	if err := os.Rename(fresh, dest); err != nil {
		_ = os.Rename(old, dest) // put the old one back
		return err
	}
	return os.RemoveAll(old)
}

func untar(tarball, dir string) error {
	f, err := os.Open(tarball)
	if err != nil {
		return err
	}
	defer f.Close()
	gz, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	tr := tar.NewReader(gz)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	for {
		h, err := tr.Next()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		name := stripTop(h.Name)
		if name == "" {
			continue
		}
		path, err := inside(dir, name)
		if err != nil {
			return err
		}
		switch h.Typeflag {
		case tar.TypeDir:
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
		case tar.TypeReg:
			if err := writeFile(path, tr, h.FileInfo().Mode().Perm()|0o600); err != nil {
				return err
			}
		case tar.TypeSymlink:
			// Only links that stay inside the app (libfoo.so -> libfoo.so.1).
			// (A tarball's paths use "/" wherever it is unpacked.)
			if _, err := inside(filepath.Dir(path), h.Linkname); err != nil || filepath.IsAbs(h.Linkname) || strings.HasPrefix(h.Linkname, "/") {
				return fmt.Errorf("the update contains a link out of its folder: %q", h.Name)
			}
			if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
				return err
			}
			if err := os.Symlink(h.Linkname, path); err != nil {
				return err
			}
		}
	}
}

func writeFile(path string, r io.Reader, mode fs.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	out, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, mode)
	if err != nil {
		return err
	}
	_, err = io.Copy(out, r)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}

// leftover marks files moved aside by ApplyWindows.
const leftover = ".old-"

// ApplyWindows replaces the installed app at dest with the content of a
// release zip. Windows won't overwrite a running program or a loaded DLL,
// but it will rename them: each file in the way is moved aside, the new one
// takes its name, and the leftovers are removed the next time kMessage
// starts (CleanLeftovers). The running program keeps running meanwhile.
func ApplyWindows(zipFile, dest string) error {
	fresh := dest + ".new"
	if err := os.RemoveAll(fresh); err != nil {
		return err
	}
	if err := unzip(zipFile, fresh); err != nil {
		os.RemoveAll(fresh)
		return err
	}
	defer os.RemoveAll(fresh)
	if _, err := os.Stat(filepath.Join(fresh, "kmessage.exe")); err != nil {
		return errors.New("the update doesn't contain kMessage")
	}
	stamp := fmt.Sprintf("%s%d", leftover, time.Now().UnixNano())
	return filepath.WalkDir(fresh, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(fresh, path)
		target := filepath.Join(dest, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		if _, err := os.Lstat(target); err == nil {
			if err := os.Rename(target, target+stamp); err != nil {
				return err
			}
		}
		return os.Rename(path, target)
	})
}

// CleanLeftovers removes what an earlier update moved aside. Files still in
// use (the old program hasn't exited yet) are left for the next start.
func CleanLeftovers(dest string) {
	_ = filepath.WalkDir(dest, func(path string, d fs.DirEntry, err error) error {
		if err == nil && !d.IsDir() && strings.Contains(d.Name(), leftover) {
			_ = os.Remove(path)
		}
		return nil
	})
}

func unzip(zipFile, dir string) error {
	zr, err := zip.OpenReader(zipFile)
	if err != nil {
		return err
	}
	defer zr.Close()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	for _, f := range zr.File {
		name := stripTop(f.Name)
		if name == "" {
			continue
		}
		path, err := inside(dir, name)
		if err != nil {
			return err
		}
		if f.FileInfo().IsDir() {
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err
			}
			continue
		}
		in, err := f.Open()
		if err != nil {
			return err
		}
		err = writeFile(path, in, 0o755)
		in.Close()
		if err != nil {
			return err
		}
	}
	return nil
}
