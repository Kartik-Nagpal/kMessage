package db

import (
	"fmt"
	"os"
	"path/filepath"
)

// SelfCheck proves that this build's SQLite can do what search needs
// (accent-insensitive prefix matching and snippets) by doing it in a
// throwaway database under dir. It returns the SQLite version.
//
// It exists because the core is compiled three ways (Linux, Windows, Android)
// and a build that silently lost full-text search would only show up as an
// empty search box.
func SelfCheck(dir string) (string, error) {
	tmp, err := os.MkdirTemp(dir, "dbcheck-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(tmp)
	d, err := Open(filepath.Join(tmp, "check.db"))
	if err != nil {
		return "", err
	}
	defer d.Close()
	v, err := d.SQLiteVersion()
	if err != nil {
		return "", err
	}
	for _, q := range []string{
		`CREATE VIRTUAL TABLE temp.probe USING fts5(text, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3')`,
		`INSERT INTO temp.probe(rowid, text) VALUES (1, 'Café tomorrow at noon'), (2, 'nothing here')`,
	} {
		if _, err := d.w.Exec(q); err != nil {
			return v, fmt.Errorf("full-text search: %w", err)
		}
	}
	var rowid int
	var snip string
	err = d.w.QueryRow(
		"SELECT rowid, snippet(probe, 0, '\x01', '\x02', '…', 12) FROM temp.probe WHERE probe MATCH ?", `"cafe"* "tom"*`,
	).Scan(&rowid, &snip)
	if err != nil {
		return v, fmt.Errorf("full-text search: %w", err)
	}
	if want := "\x01Café\x02 \x01tomorrow\x02 at noon"; rowid != 1 || snip != want {
		return v, fmt.Errorf("full-text search returned row %d, snippet %q (want row 1, %q)", rowid, snip, want)
	}
	return v, nil
}
