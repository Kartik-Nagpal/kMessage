package importer

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"

	"kmessage/core/db"
	"kmessage/core/gm"
)

func m1Edited() *gm.Message {
	return &gm.Message{ID: "m1", ConversationID: "c1", Text: "Bakery at noon?", Status: gm.StatusReceived, Timestamp: time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)}
}

// Every old schema version imports: tables added later are simply absent.
func TestImportFromEveryOldVersion(t *testing.T) {
	for v := 1; v <= 4; v++ {
		t.Run(fmt.Sprint("v", v), func(t *testing.T) {
			dir := oldCache(t, v, func(exec func(string, ...any)) {
				exec(`INSERT INTO conversations VALUES ('c1', 1700000000000000, '{"id":"c1","name":"Ada"}')`)
				exec(`INSERT INTO messages VALUES ('m1', 'c1', 1700000000000000, NULL, '{"id":"m1","conversationId":"c1","text":"hello there","status":"received"}')`)
				exec(`INSERT INTO kv VALUES ('pins', '["c1"]')`) // no local_pins key: the legacy rule applies
			})
			rep, err := Run(context.Background(), dir, nil)
			if err != nil {
				t.Fatal(err)
			}
			if rep.OldSchema != v || rep.Messages != 1 || rep.Pins != 1 {
				t.Fatalf("%+v", rep)
			}
			d, err := db.Open(filepath.Join(dir, NewName))
			if err != nil {
				t.Fatal(err)
			}
			defer d.Close()
			if hits, _ := d.Search(context.Background(), "hello", "", 10); len(hits) != 1 {
				t.Fatalf("search: %+v", hits)
			}
			// Pinned here, not pinned on the phone, and nothing recorded: it is a local pin.
			if got := dump(t, filepath.Join(dir, NewName), `SELECT pin_order, pin_local FROM conv_local`); got != "0|1" {
				t.Fatalf("legacy pin: %s", got)
			}
			// A missing notify mark means "nothing before now needs announcing".
			if mark := kv(t, d, "notify_mark"); mark == "" {
				t.Fatal("no notify mark")
			}
		})
	}
}

// An import that is interrupted changes nothing and can simply run again.
func TestInterruptedImportLeavesTheOldCacheAlone(t *testing.T) {
	dir := oldCache(t, 4, func(exec func(string, ...any)) {
		exec(`INSERT INTO conversations VALUES ('c1', 1, '{"id":"c1"}')`)
		for i := range 1200 {
			exec(`INSERT INTO messages VALUES (?, 'c1', ?, NULL, ?)`, fmt.Sprint("m", i), i+1, fmt.Sprintf(`{"id":"m%d","conversationId":"c1","text":"word%d"}`, i, i))
		}
	})
	before, _ := os.ReadFile(filepath.Join(dir, OldName))
	ctx, cancel := context.WithCancel(context.Background())
	_, err := Run(ctx, dir, func(done, total int64) {
		if done >= 500 {
			cancel() // "the app was killed" part-way through
		}
	})
	if err == nil {
		t.Fatal("a cancelled import reported success")
	}
	left, _ := filepath.Glob(filepath.Join(dir, "kmessage.db*"))
	if len(left) != 0 {
		t.Fatalf("a failed import left files: %v", left)
	}
	if !Needed(dir) {
		t.Fatal("the import should still be needed")
	}
	after, _ := os.ReadFile(filepath.Join(dir, OldName))
	if len(after) == 0 || len(after) < len(before) {
		t.Fatal("the old cache was damaged")
	}
	// The retry succeeds with everything.
	rep, err := Run(context.Background(), dir, nil)
	if err != nil || rep.Messages != 1200 {
		t.Fatalf("retry: %+v %v", rep, err)
	}
}

// A half-written temporary database from a crashed import is thrown away.
func TestLeftoverTemporaryDatabaseIsReplaced(t *testing.T) {
	dir := oldCache(t, 4, func(exec func(string, ...any)) {
		exec(`INSERT INTO conversations VALUES ('c1', 1, '{"id":"c1"}')`)
	})
	if err := os.WriteFile(filepath.Join(dir, tmpName), []byte("garbage from a crash"), 0o600); err != nil {
		t.Fatal(err)
	}
	if rep, err := Run(context.Background(), dir, nil); err != nil || rep.Conversations != 1 {
		t.Fatalf("%+v %v", rep, err)
	}
}

func TestNothingToImport(t *testing.T) {
	if Needed(t.TempDir()) {
		t.Fatal("an empty folder needs no import")
	}
}
