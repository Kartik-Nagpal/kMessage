package update

import (
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

// The Windows updater replaces the app while it runs. Windows won't let a
// running program's files be deleted or overwritten, but it does let them be
// renamed, so the plan is: rename the old files aside, move the new ones in,
// relaunch, delete the leftovers at the next start. These two tests are the
// proof that the renames are allowed, for the program itself and for a DLL it
// has loaded (kcore.dll and Flutter's DLLs are loaded the whole time).
func TestRunningExeCanBeRenamedAndReplaced(t *testing.T) {
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	old := self + ".old"
	if err := os.Rename(self, old); err != nil {
		t.Fatalf("renaming the running exe: %v", err)
	}
	defer os.Rename(old, self)
	if err := copyFile(old, self); err != nil {
		t.Fatalf("writing a new exe under the old name: %v", err)
	}
	if err := os.Remove(self); err != nil { // the copy isn't running, so it can go
		t.Fatal(err)
	}
}

func TestLoadedDLLCanBeRenamedAndReplaced(t *testing.T) {
	dir := t.TempDir()
	dll := filepath.Join(dir, "probe.dll")
	// Any real DLL will do; a private copy so nothing else has it open.
	if err := copyFile(filepath.Join(os.Getenv("SystemRoot"), "System32", "version.dll"), dll); err != nil {
		t.Fatal(err)
	}
	h, err := syscall.LoadLibrary(dll)
	if err != nil {
		t.Fatalf("loading %s: %v", dll, err)
	}
	defer syscall.FreeLibrary(h)
	if err := os.Remove(dll); err == nil {
		t.Log("note: Windows allowed deleting a loaded DLL (not expected, but harmless)")
		return
	}
	old := dll + ".old"
	if err := os.Rename(dll, old); err != nil {
		t.Fatalf("renaming a loaded DLL: %v", err)
	}
	if err := copyFile(old, dll); err != nil {
		t.Fatalf("writing a new DLL under the old name: %v", err)
	}
}

func copyFile(src, dst string) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.Create(dst)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	return out.Close()
}
