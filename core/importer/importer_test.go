package importer

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"kmessage/core/db"
)

// The old app's schema, as its four versions created it (app/lib/data/db.dart
// at f3e11d2).
var oldSchema = []string{
	`CREATE TABLE conversations (id TEXT PRIMARY KEY, last_ts INTEGER NOT NULL, json TEXT NOT NULL);
	 CREATE TABLE messages (id TEXT PRIMARY KEY, conv_id TEXT NOT NULL, ts INTEGER NOT NULL, tmp_id TEXT, json TEXT NOT NULL);
	 CREATE INDEX messages_conv_ts ON messages(conv_id, ts DESC);
	 CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);`,
	`CREATE VIRTUAL TABLE messages_fts USING fts5(text, tokenize = 'unicode61 remove_diacritics 2', prefix = '2 3');
	 CREATE TABLE backfill (conv_id TEXT PRIMARY KEY, tail_cursor TEXT, done INTEGER NOT NULL DEFAULT 0,
	   head_ts INTEGER NOT NULL DEFAULT 0, fetched INTEGER NOT NULL DEFAULT 0, total INTEGER);`,
	`CREATE TABLE scheduled (id INTEGER PRIMARY KEY AUTOINCREMENT, conv_id TEXT NOT NULL, text TEXT NOT NULL,
	   media_path TEXT, send_at INTEGER NOT NULL, created_at INTEGER NOT NULL);`,
	`CREATE TABLE outbox (tmp_id TEXT PRIMARY KEY, conv_id TEXT NOT NULL, json TEXT NOT NULL);`,
}

// oldCache builds an old cache at the given schema version and returns its folder.
func oldCache(t *testing.T, version int, fill func(exec func(q string, args ...any))) string {
	t.Helper()
	dir := t.TempDir()
	old, err := sql.Open("sqlite3", filepath.Join(dir, OldName))
	if err != nil {
		t.Fatal(err)
	}
	defer old.Close()
	exec := func(q string, args ...any) {
		t.Helper()
		if _, err := old.Exec(q, args...); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	exec(`PRAGMA journal_mode = WAL`)
	for _, s := range oldSchema[:version] {
		exec(s)
	}
	exec(fmt.Sprintf(`PRAGMA user_version = %d`, version))
	fill(exec)
	return dir
}

func kv(t *testing.T, d *db.DB, key string) string {
	t.Helper()
	v, _, err := d.KV(context.Background(), key)
	if err != nil {
		t.Fatal(err)
	}
	return v
}

func TestImportEverything(t *testing.T) {
	draftFile := filepath.Join(t.TempDir(), "photo.jpg")
	if err := os.WriteFile(draftFile, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	dir := oldCache(t, 4, func(exec func(string, ...any)) {
		exec(`INSERT INTO conversations VALUES ('c1', 1700000000000000, ?)`,
			`{"id":"c1","name":"Ada","isGroup":false,"isRcs":true,"unread":true,"pinned":true,"archived":false,"lastMessageAt":"2026-12-01T10:00:00Z","lastMessageId":"m2","preview":"see you","participants":[{"id":"p1","name":"Ada","number":"+15550001","isVisible":true},{"id":"me","name":"Me","isMe":true}]}`)
		exec(`INSERT INTO conversations VALUES ('c2', 1700000001000000, ?)`, `{"id":"c2","name":"Group","isGroup":true,"isRcs":true,"unread":false,"pinned":false,"archived":true}`)
		exec(`INSERT INTO conversations VALUES ('bad', 1, 'not json')`)
		exec(`INSERT INTO messages VALUES ('m1', 'c1', 1700000000000000, NULL, ?)`,
			`{"id":"m1","conversationId":"c1","senderId":"p1","fromMe":false,"timestamp":"2026-12-01T09:00:00Z","text":"Café at noon?","status":"received","rawStatus":"INCOMING_COMPLETE","transport":"rcs","media":[{"id":"file1","key":"a2V5","mimeType":"image/jpeg","actionMessageId":"a1","thumbnailId":"t1","thumbnailKey":"dGs="}],"reactions":[{"emoji":"👍","participantIds":["me"]}]}`)
		exec(`INSERT INTO messages VALUES ('m2', 'c1', 1700000002000000, 'tmp-9', ?)`,
			`{"id":"m2","conversationId":"c1","fromMe":true,"timestamp":"2026-12-01T10:00:00Z","text":"see you","status":"delivered","transport":"rcs","tmpId":"tmp-9"}`)
		exec(`INSERT INTO messages VALUES ('m3', 'c1', 1700000003000000, NULL, ?)`, `{"id":"m3","conversationId":"c1","text":"gone","status":"deleted"}`)
		exec(`INSERT INTO messages VALUES ('m4', 'c2', 1700000004000000, NULL, ?)`, `{"id":"m4"}`) // almost nothing: defaults apply
		exec(`INSERT INTO messages VALUES ('junk', 'c2', 5, NULL, '{')`)
		exec(`INSERT INTO backfill VALUES ('c1', NULL, 1, 1700000002000000, 2, NULL)`)
		exec(`INSERT INTO backfill VALUES ('c2', '{"lastItemId":"m4","lastItemTimestamp":1700000004000000}', 0, 1700000004000000, 1, NULL)`)
		exec(`INSERT INTO scheduled (conv_id, text, send_at, created_at) VALUES ('c1', 'later', 1900000000000, 1700000000000)`)
		exec(`INSERT INTO outbox VALUES ('tmp-f', 'c1', ?)`,
			`{"id":"tmp-f","tmpId":"tmp-f","conversationId":"c1","fromMe":true,"timestamp":"2026-12-01T11:00:00Z","text":"","status":"failed","transport":"pending","replyToId":"m1","media":[{"id":"tmp-f","localPath":"/tmp/a.jpg","name":"a.jpg","mimeType":"image/jpeg"}]}`)
		for k, v := range map[string]string{
			"pins":                 `["c2","c1"]`,
			"local_pins":           `["c2"]`,
			"local_unpins":         `["c9"]`,
			"muted":                `["c2"]`,
			"local_unread":         `["c1"]`,
			"drafts":               fmt.Sprintf(`{"c1":{"text":"half a thought","files":[%q,"/nowhere/gone.png"]},"c2":{"files":["/nowhere/also-gone.png"]}}`, draftFile),
			"settings":             `{"theme":"dark","fontScale":1.2,"swipeRight":"pin","backfill":false,"notificationPreview":false,"enterToSend":true}`,
			"phone_rcs":            `{"hasRcs":true,"sendReadReceipts":true,"showTypingIndicators":false}`,
			"plain_session_warned": `1`,
			"contacts":             `{"at":"2026-12-10T08:00:00.000Z","all":[{"name":"Ada","number":"+15550001","participantId":"p1","color":"#111"}],"top":[{"name":"Bo","number":"+15550002"}]}`,
			"notify_mark":          `2026-12-10T09:30:00.000Z`,
			"avatar_checked":       `{"p1":1765000000000}`,
			"pins_seeded":          `1`,
		} {
			exec(`INSERT INTO kv VALUES (?, ?)`, k, v)
		}
	})

	if !Needed(dir) {
		t.Fatal("an old cache with no new database should need importing")
	}
	var lastDone, lastTotal int64
	rep, err := Run(context.Background(), dir, func(done, total int64) { lastDone, lastTotal = done, total })
	if err != nil {
		t.Fatal(err)
	}
	if rep.OldSchema != 4 || rep.Conversations != 2 || rep.Messages != 4 || rep.Attachments != 1 || rep.Pins != 2 ||
		rep.Drafts != 1 || rep.Scheduled != 1 || rep.Unsent != 1 || rep.Muted != 1 || rep.Unread != 1 {
		t.Errorf("report: %+v", rep)
	}
	if rep.Skipped["conversation: unreadable"] != 1 || rep.Skipped["message: unreadable"] != 1 || rep.Skipped["draft attachment: file is gone"] != 2 {
		t.Errorf("skipped: %v", rep.Skipped)
	}
	if fmt.Sprint(rep.UnknownKeys) != "[pins_seeded]" || lastDone != 5 || lastTotal != 5 {
		t.Errorf("unknown %v, progress %d/%d", rep.UnknownKeys, lastDone, lastTotal)
	}
	// The old cache is gone, the new database and the report are there, nothing temporary is left.
	left, _ := filepath.Glob(filepath.Join(dir, "*"))
	var names []string
	for _, p := range left {
		names = append(names, filepath.Base(p))
	}
	if got := strings.Join(names, " "); got != ReportName+" "+NewName {
		t.Errorf("files after import: %s", got)
	}
	if Needed(dir) {
		t.Error("a second import should not be needed")
	}

	ctx := context.Background()
	d, err := db.Open(filepath.Join(dir, NewName))
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	c1, _ := d.Conversation(ctx, "c1")
	if c1 == nil || c1.Name != "Ada" || !c1.IsRCS || !c1.Unread || !c1.Pinned || c1.LastMessageID != "m2" || len(c1.Participants) != 2 ||
		!c1.Participants[1].IsMe || !c1.Participants[1].IsVisible /* unknown counts as visible */ {
		t.Errorf("c1: %+v", c1)
	}
	m1, _ := d.Message(ctx, "m1")
	if m1 == nil || m1.Text != "Café at noon?" || len(m1.Media) != 1 || string(m1.Media[0].Key) != "key" || string(m1.Media[0].ThumbnailKey) != "tk" ||
		m1.Media[0].ActionMessageID != "a1" || len(m1.Reactions) != 1 || m1.Reactions[0].Emoji != "👍" || m1.Timestamp.Hour() != 9 {
		t.Errorf("m1: %+v", m1)
	}
	if m, _ := d.MessageByTmpID(ctx, "tmp-9"); m == nil || m.ID != "m2" {
		t.Errorf("tmp id lookup: %+v", m)
	}
	if m4, _ := d.Message(ctx, "m4"); m4 == nil || m4.ConversationID != "c2" || m4.Status != "other" || m4.Transport != "unknown" || m4.Timestamp.UnixMicro() != 1700000004000000 {
		t.Errorf("m4 defaults: %+v", m4)
	}
	// Search was rebuilt: accent-insensitive, and the deleted message isn't found.
	if hits, _ := d.Search(ctx, "cafe", "", 10); len(hits) != 1 || hits[0].ID != "m1" {
		t.Errorf("search cafe: %+v", hits)
	}
	if hits, _ := d.Search(ctx, "gone", "", 10); len(hits) != 0 {
		t.Errorf("a deleted message was found: %+v", hits)
	}
	if err := d.SearchIntegrity(ctx); err != nil {
		t.Error(err)
	}
	// ...and stays right for writes after the import (the triggers are back).
	if err := d.UpsertMessages(ctx, 2, m1Edited()); err != nil {
		t.Fatal(err)
	}
	if hits, _ := d.Search(ctx, "bakery", "", 10); len(hits) != 1 {
		t.Errorf("search after a post-import write: %+v", hits)
	}

	for key, want := range map[string]string{
		"settings":             `{"checkForUpdates":true,"downloadHistory":false,"includePrereleases":false,"notificationPreview":false,"notificationSound":true,"notifications":true,"notifyWhenFocused":false,"sendTypingIndicators":true}`,
		"ui_prefs":             `{"enterToSend":true,"fontScale":1.2,"swipeRight":"pin","theme":"dark"}`,
		"phone_rcs":            `{"hasRcs":true,"sendReadReceipts":true,"showTypingIndicators":false}`,
		"plain_session_warned": `1`,
		"legacy:pins_seeded":   `1`,
		"notify_mark":          `1796895000000000`,
		"contacts_fetched_at":  `1796889600000000`,
	} {
		if got := kv(t, d, key); got != want {
			t.Errorf("kv %s = %s, want %s", key, got, want)
		}
	}
	got := dump(t, filepath.Join(dir, NewName), `SELECT conv_id, pin_order, pin_local, unpin_local, draft_text, want_muted, want_unread, want_sent FROM conv_local ORDER BY conv_id`)
	want := "c1|1|0|0|half a thought|<nil>|1|0\nc2|0|1|0||1|<nil>|0\nc9|<nil>|0|1||<nil>|<nil>|0"
	if got != want {
		t.Errorf("conv_local:\n%s\nwant:\n%s", got, want)
	}
	if got := dump(t, filepath.Join(dir, NewName), `SELECT conv_id, idx, path FROM draft_attachments`); got != "c1|0|"+draftFile {
		t.Errorf("draft attachments: %s", got)
	}
	if _, err := os.Stat(draftFile); err != nil {
		t.Error("the import must never delete a draft's file")
	}
	if got := dump(t, filepath.Join(dir, NewName), `SELECT conv_id, text, file_path, mime, reply_to_id, state, send_at, tmp_id = 'tmp-f' FROM outbox ORDER BY id`); got !=
		"c1|later|||"+"|queued|1900000000000000|0\nc1||/tmp/a.jpg|image/jpeg|m1|failed|<nil>|1" {
		t.Errorf("outbox: %s", got)
	}
	if got := dump(t, filepath.Join(dir, NewName), `SELECT conv_id, tail_id, tail_ts, done, head_ts, fetched FROM sync_state ORDER BY conv_id`); got !=
		"c1||0|1|1700000002000000|2\nc2|m4|1700000004000000|0|1700000004000000|1" {
		t.Errorf("sync_state: %s", got)
	}
	if got := dump(t, filepath.Join(dir, NewName), `SELECT top, name, number FROM contacts ORDER BY idx`); got != "0|Ada|+15550001\n1|Bo|+15550002" {
		t.Errorf("contacts: %s", got)
	}
}

func dump(t *testing.T, path, query string) string {
	t.Helper()
	raw, err := sql.Open("sqlite3", path)
	if err != nil {
		t.Fatal(err)
	}
	defer raw.Close()
	rows, err := raw.Query(query)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	var lines []string
	for rows.Next() {
		vals := make([]any, len(cols))
		ptrs := make([]any, len(cols))
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		if err := rows.Scan(ptrs...); err != nil {
			t.Fatal(err)
		}
		var parts []string
		for _, v := range vals {
			if b, ok := v.([]byte); ok {
				v = string(b)
			}
			parts = append(parts, fmt.Sprint(v))
		}
		lines = append(lines, strings.Join(parts, "|"))
	}
	return strings.Join(lines, "\n")
}
