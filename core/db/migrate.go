package db

import "fmt"

// migrations[i] takes the schema from version i to i+1. Versions only go
// forward: an update never has to undo one. Never edit a step that has
// shipped; add a new one.
var migrations []string // filled in schema.go

func (d *DB) migrate() error {
	var v int
	if err := d.w.QueryRow(`PRAGMA user_version`).Scan(&v); err != nil {
		return err
	}
	if v > len(migrations) {
		return fmt.Errorf("the database was written by a newer kMessage (schema %d, this build knows %d)", v, len(migrations))
	}
	for ; v < len(migrations); v++ {
		t, err := d.w.Begin()
		if err != nil {
			return err
		}
		if _, err := t.Exec(migrations[v]); err != nil {
			t.Rollback()
			return fmt.Errorf("step %d: %w", v+1, err)
		}
		if _, err := t.Exec(fmt.Sprintf(`PRAGMA user_version = %d`, v+1)); err != nil {
			t.Rollback()
			return err
		}
		if err := t.Commit(); err != nil {
			return err
		}
	}
	return nil
}
