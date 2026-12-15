// Package db is kMessage's local database: one SQLite file in the data
// folder holding every chat, message and piece of device-only state, plus the
// full-text index that search runs on.
//
// SQLite comes from mattn/go-sqlite3 (cgo). Full-text search needs the
// sqlite_fts5 build tag; core/build.sh passes it, and Open refuses to run
// without it instead of failing later on the first search.
package db

import (
	"context"
	"database/sql"
	"fmt"
	"net/url"
	"os"

	_ "github.com/mattn/go-sqlite3"
)

// DB is an open database: one connection that writes, and a pool that only
// reads (so a slow history download never blocks drawing a chat).
type DB struct {
	w *sql.DB
	r *sql.DB
}

// Open opens (creating if needed) the database file at path and brings its
// schema up to date.
func Open(path string) (*DB, error) {
	// The database holds every message: only this user may read it. SQLite
	// would create it with the default mode, so create it first.
	if f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0o600); err != nil {
		return nil, err
	} else {
		f.Close()
	}
	w, err := sql.Open("sqlite3", dsn(path, false))
	if err != nil {
		return nil, err
	}
	// One writer: SQLite allows one at a time anyway, and a single
	// connection makes "BEGIN IMMEDIATE" ordering simple.
	w.SetMaxOpenConns(1)
	d := &DB{w: w}
	if err := d.checkBuild(); err != nil {
		w.Close()
		return nil, err
	}
	if err := d.migrate(); err != nil {
		w.Close()
		return nil, fmt.Errorf("database schema: %w", err)
	}
	r, err := sql.Open("sqlite3", dsn(path, true))
	if err != nil {
		w.Close()
		return nil, err
	}
	r.SetMaxOpenConns(4)
	d.r = r
	return d, nil
}

// OpenReadOnly opens an existing database for reading only, for looking at
// the data of a kMessage that may be running. Nothing is created, migrated
// or written; every write fails.
func OpenReadOnly(path string) (*DB, error) {
	if _, err := os.Stat(path); err != nil {
		return nil, err
	}
	r, err := sql.Open("sqlite3", dsn(path, true))
	if err != nil {
		return nil, err
	}
	r.SetMaxOpenConns(4)
	d := &DB{w: r, r: r}
	var v int
	if err := r.QueryRow(`PRAGMA user_version`).Scan(&v); err != nil {
		r.Close()
		return nil, err
	}
	if v != len(migrations) {
		r.Close()
		return nil, fmt.Errorf("the database has schema %d and this build reads %d: open it once with a matching kMessage", v, len(migrations))
	}
	return d, nil
}

func dsn(path string, readOnly bool) string {
	q := url.Values{}
	q.Set("_journal_mode", "WAL")
	q.Set("_synchronous", "NORMAL")
	q.Set("_busy_timeout", "5000")
	q.Set("_foreign_keys", "on")
	if readOnly {
		q.Set("mode", "ro")
		q.Set("_query_only", "on")
	} else {
		q.Set("_txlock", "immediate")
	}
	return "file:" + (&url.URL{Path: path}).EscapedPath() + "?" + q.Encode()
}

// checkBuild fails when the library was built without full-text search.
func (d *DB) checkBuild() error {
	var on int
	if err := d.w.QueryRow(`SELECT sqlite_compileoption_used('ENABLE_FTS5')`).Scan(&on); err != nil {
		return err
	}
	if on == 0 {
		return fmt.Errorf("this build has no full-text search (SQLite FTS5): build the core with core/build.sh, which passes -tags sqlite_fts5")
	}
	return nil
}

// SQLiteVersion reports the SQLite library compiled into the core.
func (d *DB) SQLiteVersion() (string, error) {
	var v string
	err := d.w.QueryRow(`SELECT sqlite_version()`).Scan(&v)
	return v, err
}

// Close closes both sides. Safe on a nil DB.
func (d *DB) Close() error {
	if d == nil {
		return nil
	}
	var first error
	if d.r != nil && d.r != d.w {
		first = d.r.Close()
	}
	if err := d.w.Close(); err != nil && first == nil {
		first = err
	}
	return first
}

// tx runs fn in one write transaction, rolling back on error or panic.
func (d *DB) tx(ctx context.Context, fn func(*sql.Tx) error) (err error) {
	t, err := d.w.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() {
		if p := recover(); p != nil {
			t.Rollback()
			panic(p)
		}
		if err != nil {
			t.Rollback()
			return
		}
		err = t.Commit()
	}()
	return fn(t)
}
