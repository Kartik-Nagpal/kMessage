// Package importer moves a device's data from the old app's cache (cache.db,
// rows kept as JSON) into the rebuilt database, once.
//
// It is all or nothing. The new database is built under a temporary name and
// only takes its real name after everything has been copied and counted; the
// old file is deleted only after that. If anything goes wrong, or the app is
// killed part-way, the old file is untouched and the import simply runs again
// next time.
package importer

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	_ "github.com/mattn/go-sqlite3"

	"kmessage/core/db"
	"kmessage/core/gm"
)

const (
	// OldName and NewName are the database files in the data folder.
	OldName = "cache.db"
	NewName = "kmessage.db"
	tmpName = "kmessage.db.tmp"
	// ReportName is written beside the database: counts and reasons only,
	// never message content.
	ReportName = "import-report.json"
)

// Report says what an import did.
type Report struct {
	At            time.Time      `json:"at"`
	Seconds       float64        `json:"seconds"`
	OldSchema     int            `json:"oldSchema"`
	Conversations int64          `json:"conversations"`
	Messages      int64          `json:"messages"`
	Attachments   int64          `json:"attachments"`
	Pins          int            `json:"pins"`
	Drafts        int            `json:"drafts"`
	Scheduled     int            `json:"scheduled"`
	Unsent        int            `json:"unsent"`
	Muted         int            `json:"muted"`
	Unread        int            `json:"unread"`
	Skipped       map[string]int `json:"skipped"` // reason -> rows left out
	UnknownKeys   []string       `json:"unknownKeys"`
}

// Needed reports whether dir holds an old cache that hasn't been imported.
func Needed(dir string) bool {
	if _, err := os.Stat(filepath.Join(dir, NewName)); err == nil {
		return false
	}
	_, err := os.Stat(filepath.Join(dir, OldName))
	return err == nil
}

// Run imports dir's old cache. progress, if not nil, is called with the
// number of messages copied so far and the total. On success the new
// database exists and the old one is gone.
func Run(ctx context.Context, dir string, progress func(done, total int64)) (*Report, error) {
	start := time.Now()
	oldPath, tmpPath := filepath.Join(dir, OldName), filepath.Join(dir, tmpName)
	removeDB(tmpPath) // left by an import that was interrupted

	old, err := sql.Open("sqlite3", "file:"+oldPath+"?_busy_timeout=5000")
	if err != nil {
		return nil, err
	}
	defer old.Close()
	old.SetMaxOpenConns(1)
	// Recent messages may only be in the write-ahead log.
	if _, err := old.ExecContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE)`); err != nil {
		return nil, fmt.Errorf("reading the old cache: %w", err)
	}

	rep := &Report{At: start.UTC(), Skipped: map[string]int{}}
	if err := old.QueryRowContext(ctx, `PRAGMA user_version`).Scan(&rep.OldSchema); err != nil {
		return nil, err
	}
	fresh, err := db.Open(tmpPath)
	if err != nil {
		return nil, err
	}
	im := &run{ctx: ctx, old: old, rep: rep, dir: dir, progress: progress}
	err = fresh.BulkLoad(ctx, func(l *db.Loader) error {
		im.l = l
		return im.all()
	})
	if err == nil {
		err = im.verify(fresh)
	}
	if err == nil {
		err = fresh.Compact(ctx)
	}
	if cerr := fresh.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		removeDB(tmpPath)
		return nil, fmt.Errorf("import failed (nothing was changed): %w", err)
	}
	rep.Seconds = time.Since(start).Seconds()
	if b, mErr := json.MarshalIndent(rep, "", "  "); mErr == nil {
		_ = os.WriteFile(filepath.Join(dir, ReportName), b, 0o600)
	}
	old.Close()
	if err := os.Rename(tmpPath, filepath.Join(dir, NewName)); err != nil {
		removeDB(tmpPath)
		return nil, err
	}
	// Only now, with the new database in place, does the old one go.
	removeDB(oldPath)
	return rep, nil
}

func removeDB(path string) {
	for _, suffix := range []string{"", "-wal", "-shm", "-journal"} {
		os.Remove(path + suffix)
	}
}

type run struct {
	ctx      context.Context
	old      *sql.DB
	l        *db.Loader
	rep      *Report
	dir      string
	progress func(done, total int64)

	googlePinned map[string]bool
	known        map[string]bool // conversation ids imported
}

func (r *run) hasTable(name string) bool {
	var n int
	_ = r.old.QueryRowContext(r.ctx, `SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, name).Scan(&n)
	return n > 0
}

func (r *run) all() error {
	for _, step := range []func() error{r.conversations, r.messages, r.history, r.scheduled, r.unsent, r.kv} {
		if err := step(); err != nil {
			return err
		}
		if err := r.ctx.Err(); err != nil {
			return err
		}
	}
	return nil
}

func (r *run) conversations() error {
	r.googlePinned, r.known = map[string]bool{}, map[string]bool{}
	rows, err := r.old.QueryContext(r.ctx, `SELECT id, last_ts, json FROM conversations`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var id, raw string
		var lastTs int64
		if err := rows.Scan(&id, &lastTs, &raw); err != nil {
			return err
		}
		var c gm.Conversation
		if err := json.Unmarshal([]byte(raw), &c); err != nil || id == "" {
			r.rep.Skipped["conversation: unreadable"]++
			continue
		}
		c.ID = id
		if c.LastMessageAt.IsZero() || c.LastMessageAt.Unix() <= 0 {
			c.LastMessageAt = time.UnixMicro(lastTs)
		}
		// The old data only recorded "visible" when true, and the old app
		// treated everyone as visible; keep that until the phone says otherwise.
		if err := r.l.Conversation(&c, false); err != nil {
			return err
		}
		r.googlePinned[id], r.known[id] = c.Pinned, true
		r.rep.Conversations++
	}
	return rows.Err()
}

func (r *run) messages() error {
	var total int64
	if err := r.old.QueryRowContext(r.ctx, `SELECT count(*) FROM messages`).Scan(&total); err != nil {
		return err
	}
	rows, err := r.old.QueryContext(r.ctx, `SELECT id, conv_id, ts, tmp_id, json FROM messages`)
	if err != nil {
		return err
	}
	defer rows.Close()
	var seen int64
	batch := make([]*gm.Message, 0, 500)
	flush := func() error {
		err := r.l.Messages(1, batch...)
		batch = batch[:0]
		if r.progress != nil {
			r.progress(seen, total)
		}
		return err
	}
	for rows.Next() {
		var id, convID, raw string
		var ts int64
		var tmp sql.NullString
		if err := rows.Scan(&id, &convID, &ts, &tmp, &raw); err != nil {
			return err
		}
		seen++
		var m gm.Message
		if err := json.Unmarshal([]byte(raw), &m); err != nil || id == "" {
			r.rep.Skipped["message: unreadable"]++
			continue
		}
		m.ID, m.ConversationID = id, convID
		if m.Timestamp.IsZero() || m.Timestamp.Unix() <= 0 {
			m.Timestamp = time.UnixMicro(ts)
		}
		if m.TmpID == "" {
			m.TmpID = tmp.String
		}
		if m.Status == "" {
			m.Status = gm.StatusOther
		}
		r.rep.Messages++
		r.rep.Attachments += int64(len(m.Media))
		mm := m
		batch = append(batch, &mm)
		if len(batch) == cap(batch) {
			if err := flush(); err != nil {
				return err
			}
			if err := r.ctx.Err(); err != nil {
				return err
			}
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	return flush()
}

func (r *run) history() error {
	if !r.hasTable("backfill") {
		return nil
	}
	rows, err := r.old.QueryContext(r.ctx, `SELECT conv_id, tail_cursor, done, head_ts, fetched FROM backfill`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var convID string
		var cursor sql.NullString
		var done, headTs, fetched int64
		if err := rows.Scan(&convID, &cursor, &done, &headTs, &fetched); err != nil {
			return err
		}
		var cur gm.Cursor
		if cursor.Valid {
			_ = json.Unmarshal([]byte(cursor.String), &cur)
		}
		if err := r.l.Exec(`INSERT OR REPLACE INTO sync_state (conv_id, tail_id, tail_ts, done, head_ts, fetched) VALUES (?,?,?,?,?,?)`,
			convID, cur.LastItemID, cur.LastItemTimestamp, done, headTs, fetched); err != nil {
			return err
		}
	}
	return rows.Err()
}

// scheduled: "send later" messages become outbox rows with a send time.
func (r *run) scheduled() error {
	if !r.hasTable("scheduled") {
		return nil
	}
	rows, err := r.old.QueryContext(r.ctx, `SELECT conv_id, text, send_at, created_at FROM scheduled ORDER BY id`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var convID, text string
		var sendAtMs, createdMs int64
		if err := rows.Scan(&convID, &text, &sendAtMs, &createdMs); err != nil {
			return err
		}
		if err := r.l.Exec(`INSERT INTO outbox (tmp_id, conv_id, text, state, send_at, created_at, queued_at, rev) VALUES (?,?,?,'queued',?,?,?,1)`,
			gm.NewTmpID(), convID, text, sendAtMs*1000, createdMs*1000, sendAtMs*1000); err != nil {
			return err
		}
		r.rep.Scheduled++
	}
	return rows.Err()
}

// unsent: messages that failed to send and were kept for Try Again.
func (r *run) unsent() error {
	if !r.hasTable("outbox") {
		return nil
	}
	rows, err := r.old.QueryContext(r.ctx, `SELECT tmp_id, conv_id, json FROM outbox`)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var tmpID, convID, raw string
		if err := rows.Scan(&tmpID, &convID, &raw); err != nil {
			return err
		}
		var m struct {
			Text      string    `json:"text"`
			ReplyToID string    `json:"replyToId"`
			Timestamp time.Time `json:"timestamp"`
			Media     []struct {
				LocalPath string `json:"localPath"`
				Name      string `json:"name"`
				MimeType  string `json:"mimeType"`
			} `json:"media"`
		}
		if err := json.Unmarshal([]byte(raw), &m); err != nil || tmpID == "" {
			r.rep.Skipped["unsent message: unreadable"]++
			continue
		}
		var path, name, mime string
		if len(m.Media) > 0 {
			path, name, mime = m.Media[0].LocalPath, m.Media[0].Name, m.Media[0].MimeType
		}
		at := m.Timestamp.UnixMicro()
		if m.Timestamp.IsZero() {
			at = time.Now().UnixMicro()
		}
		// Same tmpId: if the phone did send it after all, its echo still matches.
		if err := r.l.Exec(`INSERT OR IGNORE INTO outbox (tmp_id, conv_id, text, file_path, file_name, mime, reply_to_id, state, error, created_at, queued_at, rev)
VALUES (?,?,?,?,?,?,?,'failed','Not delivered',?,?,1)`, tmpID, convID, m.Text, path, name, mime, m.ReplyToID, at, at); err != nil {
			return err
		}
		r.rep.Unsent++
	}
	return rows.Err()
}

func (r *run) local(convID, set string, args ...any) error {
	if err := r.l.Exec(`INSERT OR IGNORE INTO conv_local (conv_id) VALUES (?)`, convID); err != nil {
		return err
	}
	return r.l.Exec(`UPDATE conv_local SET `+set+` WHERE conv_id = ?`, append(args, convID)...)
}

func (r *run) kv() error {
	vals := map[string]string{}
	rows, err := r.old.QueryContext(r.ctx, `SELECT key, value FROM kv`)
	if err != nil {
		return err
	}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			rows.Close()
			return err
		}
		vals[k] = v
	}
	if err := rows.Close(); err != nil {
		return err
	}
	list := func(key string) (out []string, present bool) {
		raw, ok := vals[key]
		delete(vals, key)
		if !ok {
			return nil, false
		}
		_ = json.Unmarshal([]byte(raw), &out)
		return out, true
	}
	now := time.Now().UnixMicro()

	// Pins: the order is this device's; which of them exist only here is
	// either recorded or (older versions) worked out from what the phone pins.
	pins, _ := list("pins")
	localPins, haveLocal := list("local_pins")
	isLocal := map[string]bool{}
	for _, id := range localPins {
		isLocal[id] = true
	}
	for i, id := range pins {
		local := isLocal[id]
		if !haveLocal {
			local = !r.googlePinned[id]
		}
		if err := r.local(id, `pin_order = ?, pin_local = ?`, i, local); err != nil {
			return err
		}
		r.rep.Pins++
	}
	if unpins, _ := list("local_unpins"); true {
		for _, id := range unpins {
			if err := r.local(id, `unpin_local = 1`); err != nil {
				return err
			}
		}
	}
	// Hide Alerts and Mark Unread were device-only; they now sync, so they
	// are queued as changes to send to the phone after the first connection.
	if muted, _ := list("muted"); true {
		for _, id := range muted {
			if err := r.local(id, `want_muted = 1, want_since = ?, want_sent = 0`, now); err != nil {
				return err
			}
			r.rep.Muted++
		}
	}
	if unread, _ := list("local_unread"); true {
		for _, id := range unread {
			if err := r.local(id, `want_unread = 1, want_since = ?, want_sent = 0`, now); err != nil {
				return err
			}
			r.rep.Unread++
		}
	}

	if raw, ok := vals["drafts"]; ok {
		delete(vals, "drafts")
		var drafts map[string]struct {
			Text  string   `json:"text"`
			Files []string `json:"files"`
		}
		_ = json.Unmarshal([]byte(raw), &drafts)
		for convID, d := range drafts {
			n := 0
			for _, path := range d.Files {
				if _, err := os.Stat(path); err != nil {
					r.rep.Skipped["draft attachment: file is gone"]++
					continue // never deleted, just not carried over
				}
				if err := r.l.Exec(`INSERT INTO draft_attachments (conv_id, idx, path) VALUES (?,?,?)`, convID, n, path); err != nil {
					return err
				}
				n++
			}
			if d.Text == "" && n == 0 {
				continue
			}
			if err := r.local(convID, `draft_text = ?`, d.Text); err != nil {
				return err
			}
			r.rep.Drafts++
		}
	}

	if raw, ok := vals["settings"]; ok {
		delete(vals, "settings")
		engine, ui := splitSettings(raw)
		if err := r.setKV("settings", engine); err != nil {
			return err
		}
		if err := r.setKV("ui_prefs", ui); err != nil {
			return err
		}
	}

	if raw, ok := vals["contacts"]; ok {
		delete(vals, "contacts")
		var c struct {
			At  string           `json:"at"`
			All []map[string]any `json:"all"`
			Top []map[string]any `json:"top"`
		}
		_ = json.Unmarshal([]byte(raw), &c)
		put := func(list []map[string]any, top int) error {
			for _, p := range list {
				s := func(k string) string { v, _ := p[k].(string); return v }
				if err := r.l.Exec(`INSERT INTO contacts (top, name, number, participant_id, color) VALUES (?,?,?,?,?)`,
					top, s("name"), s("number"), s("participantId"), s("color")); err != nil {
					return err
				}
			}
			return nil
		}
		if err := put(c.All, 0); err != nil {
			return err
		}
		if err := put(c.Top, 1); err != nil {
			return err
		}
		if t, err := time.Parse(time.RFC3339Nano, c.At); err == nil {
			if err := r.setKV("contacts_fetched_at", fmt.Sprint(t.UnixMicro())); err != nil {
				return err
			}
		}
	}

	if raw, ok := vals["avatar_checked"]; ok {
		delete(vals, "avatar_checked")
		var checked map[string]int64
		_ = json.Unmarshal([]byte(raw), &checked)
		for key, ms := range checked {
			if err := r.l.Exec(`INSERT OR REPLACE INTO avatars (key, checked_ms) VALUES (?,?)`, key, ms); err != nil {
				return err
			}
		}
	}

	// The notification mark: messages newer than it haven't been announced.
	mark := now
	if raw, ok := vals["notify_mark"]; ok {
		delete(vals, "notify_mark")
		if t, err := parseDartTime(raw); err == nil {
			mark = t.UnixMicro()
		}
	}
	if err := r.setKV("notify_mark", fmt.Sprint(mark)); err != nil {
		return err
	}
	for _, key := range []string{"phone_rcs", "plain_session_warned"} {
		if raw, ok := vals[key]; ok {
			delete(vals, key)
			if err := r.setKV(key, raw); err != nil {
				return err
			}
		}
	}
	// Anything else is kept under a prefix rather than thrown away.
	for key, raw := range vals {
		r.rep.UnknownKeys = append(r.rep.UnknownKeys, key)
		if err := r.setKV("legacy:"+key, raw); err != nil {
			return err
		}
	}
	sort.Strings(r.rep.UnknownKeys)
	return nil
}

func (r *run) setKV(key, value string) error {
	return r.l.Exec(`INSERT OR REPLACE INTO kv (key, value) VALUES (?, ?)`, key, value)
}

// parseDartTime reads a time as Dart's toIso8601String writes it (with or
// without a zone).
func parseDartTime(s string) (time.Time, error) {
	for _, layout := range []string{time.RFC3339Nano, "2006-01-02T15:04:05.999999999"} {
		if t, err := time.Parse(layout, s); err == nil {
			return t, nil
		}
	}
	return time.Time{}, errors.New("unrecognised time")
}

// splitSettings divides the old app's one settings object into the
// preferences the engine acts on and the ones that are the UI's business.
// Missing values take the old app's defaults.
func splitSettings(raw string) (engine, ui string) {
	var all map[string]any
	_ = json.Unmarshal([]byte(raw), &all)
	flag := func(key string, def bool) bool {
		if v, ok := all[key].(bool); ok {
			return v
		}
		return def
	}
	e := map[string]any{
		"notifications":        flag("notifications", true),
		"notificationPreview":  flag("notificationPreview", true),
		"notificationSound":    flag("notificationSound", true),
		"notifyWhenFocused":    flag("notifyWhenFocused", false),
		"sendTypingIndicators": flag("sendTypingIndicators", true),
		"downloadHistory":      flag("backfill", true),
		"checkForUpdates":      true,
		"includePrereleases":   false,
	}
	for _, k := range []string{"notifications", "notificationPreview", "notificationSound", "notifyWhenFocused", "sendTypingIndicators", "backfill"} {
		delete(all, k)
	}
	if all == nil {
		all = map[string]any{}
	}
	eb, _ := json.Marshal(e)
	ub, _ := json.Marshal(all)
	return string(eb), string(ub)
}

// verify checks that everything read from the old cache is in the new
// database (or was counted as skipped) before the old file may be deleted.
func (r *run) verify(fresh *db.DB) error {
	var srcConvs, srcMsgs int64
	if err := r.old.QueryRowContext(r.ctx, `SELECT count(*) FROM conversations`).Scan(&srcConvs); err != nil {
		return err
	}
	if err := r.old.QueryRowContext(r.ctx, `SELECT count(*) FROM messages`).Scan(&srcMsgs); err != nil {
		return err
	}
	convs, err := fresh.ConversationCount(r.ctx)
	if err != nil {
		return err
	}
	msgs, err := fresh.MessageCount(r.ctx)
	if err != nil {
		return err
	}
	var problems []string
	if want := srcConvs - int64(r.rep.Skipped["conversation: unreadable"]); convs != want {
		problems = append(problems, fmt.Sprintf("%d of %d chats arrived", convs, want))
	}
	if want := srcMsgs - int64(r.rep.Skipped["message: unreadable"]); msgs != want {
		problems = append(problems, fmt.Sprintf("%d of %d messages arrived", msgs, want))
	}
	if err := fresh.SearchIntegrity(r.ctx); err != nil {
		problems = append(problems, "the search index doesn't match the messages: "+err.Error())
	}
	if len(problems) > 0 {
		return errors.New(strings.Join(problems, "; "))
	}
	return nil
}
