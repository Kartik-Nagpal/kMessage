package db

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

func open(t *testing.T) *DB {
	t.Helper()
	d, err := Open(filepath.Join(t.TempDir(), "kmessage.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { d.Close() })
	return d
}

// The search index depends on three FTS5 features: the unicode61 tokenizer
// with diacritics removed, prefix indexes, and snippet(). This is the check
// that a build for a new target really has them.
func TestFullTextSearchIsBuiltIn(t *testing.T) {
	dir := t.TempDir()
	v, err := SelfCheck(dir)
	if err != nil || v == "" {
		t.Fatalf("self check: %q %v", v, err)
	}
	t.Logf("SQLite %s", v)
	if left, _ := filepath.Glob(filepath.Join(dir, "*")); len(left) != 0 {
		t.Fatalf("self check left files behind: %v", left)
	}
}

func TestReadSideCannotWrite(t *testing.T) {
	d := open(t)
	if _, err := d.r.Exec(`CREATE TABLE nope (x)`); err == nil {
		t.Fatal("the read-only pool accepted a write")
	}
}

func TestNewerSchemaIsRefused(t *testing.T) {
	path := filepath.Join(t.TempDir(), "kmessage.db")
	d, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := d.w.Exec(`PRAGMA user_version = 9999`); err != nil {
		t.Fatal(err)
	}
	d.Close()
	if _, err := Open(path); err == nil {
		t.Fatal("opened a database from a newer version")
	}
}

func TestDatabaseFileIsPrivate(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("file modes don't apply")
	}
	path := filepath.Join(t.TempDir(), "kmessage.db")
	d, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	st, err := os.Stat(path)
	if err != nil || st.Mode().Perm() != 0o600 {
		t.Fatalf("mode %v, want 0600 (%v)", st.Mode().Perm(), err)
	}
}
