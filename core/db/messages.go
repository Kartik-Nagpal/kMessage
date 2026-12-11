package db

import (
	"context"
	"database/sql"
	"encoding/json"
	"regexp"
	"strings"
	"time"
	"unicode"

	"kmessage/core/gm"
)

// hasFull reports whether an attachment can be downloaded as it stands. The
// phone often sends only a preview (or nothing) for older pictures.
func hasFull(m gm.Media) bool { return m.ID != "" && len(m.Key) > 0 }

// UpsertMessages stores messages as the phone reports them, stamped with
// rev. Two rules protect what is already here:
//   - a copy of a message that has lost an attachment's file (the phone
//     sends updates with only the preview) never replaces one that has it;
//   - rows are updated in place, so the search index keeps pointing at them.
func (d *DB) UpsertMessages(ctx context.Context, rev int64, msgs ...*gm.Message) error {
	if len(msgs) == 0 {
		return nil
	}
	return d.tx(ctx, func(t *sql.Tx) error { return upsertMessages(ctx, t, rev, msgs) })
}

func upsertMessages(ctx context.Context, t *sql.Tx, rev int64, msgs []*gm.Message) error {
	up, err := t.PrepareContext(ctx, `
INSERT INTO messages (id, conv_id, ts, sender_id, sender_name, from_me, status, raw_status, transport, text, subject,
  reply_to_id, tmp_id, e2ee, reactions, n_media, rev)
VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
ON CONFLICT(id) DO UPDATE SET conv_id=excluded.conv_id, ts=excluded.ts, sender_id=excluded.sender_id,
  sender_name=excluded.sender_name, from_me=excluded.from_me, status=excluded.status, raw_status=excluded.raw_status,
  transport=excluded.transport, text=excluded.text, subject=excluded.subject, reply_to_id=excluded.reply_to_id,
  tmp_id=CASE WHEN excluded.tmp_id != '' THEN excluded.tmp_id ELSE messages.tmp_id END,
  e2ee=excluded.e2ee, reactions=excluded.reactions, n_media=excluded.n_media, rev=excluded.rev`)
	if err != nil {
		return err
	}
	defer up.Close()
	old, err := t.PrepareContext(ctx, `SELECT action_id, media_id, key, thumb_id, thumb_key FROM attachments WHERE msg_id = ?`)
	if err != nil {
		return err
	}
	defer old.Close()
	ins, err := t.PrepareContext(ctx, `INSERT INTO attachments (msg_id, idx, conv_id, ts, media_id, key, name, mime, size, width, height,
  thumb_id, thumb_key, action_id) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
	if err != nil {
		return err
	}
	defer ins.Close()

	for _, m := range msgs {
		if m == nil || m.ID == "" {
			continue
		}
		reactions := ""
		if len(m.Reactions) > 0 {
			b, _ := json.Marshal(m.Reactions)
			reactions = string(b)
		}
		status, transport := string(m.Status), m.Transport
		if status == "" {
			status = string(gm.StatusOther)
		}
		if transport == "" {
			transport = "unknown"
		}
		if _, err := up.ExecContext(ctx, m.ID, m.ConversationID, micros(m.Timestamp), m.SenderID, m.SenderName, b2i(m.FromMe),
			status, m.RawStatus, transport, m.Text, m.Subject, m.ReplyToID, m.TmpID, b2i(m.E2EE), reactions, len(m.Media), rev); err != nil {
			return err
		}
		media := m.Media
		if needsKept(media) {
			if media, err = keepFull(ctx, old, m.ID, media); err != nil {
				return err
			}
		}
		if _, err := t.ExecContext(ctx, `DELETE FROM attachments WHERE msg_id = ?`, m.ID); err != nil {
			return err
		}
		for i, a := range media {
			if _, err := ins.ExecContext(ctx, m.ID, i, m.ConversationID, micros(m.Timestamp), a.ID, nullBytes(a.Key), a.Name,
				a.MimeType, a.Size, a.Width, a.Height, a.ThumbnailID, nullBytes(a.ThumbnailKey), a.ActionMessageID); err != nil {
				return err
			}
		}
	}
	return nil
}

func nullBytes(b []byte) any {
	if len(b) == 0 {
		return nil
	}
	return b
}

func needsKept(media []gm.Media) bool {
	for _, a := range media {
		if !hasFull(a) {
			return true
		}
	}
	return false
}

// keepFull fills attachments that arrived without their file from the stored
// copy of the same attachment (matched by the id the phone uses to fetch it).
func keepFull(ctx context.Context, old *sql.Stmt, msgID string, media []gm.Media) ([]gm.Media, error) {
	rows, err := old.QueryContext(ctx, msgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	had := map[string]gm.Media{}
	for rows.Next() {
		var action string
		var a gm.Media
		if err := rows.Scan(&action, &a.ID, &a.Key, &a.ThumbnailID, &a.ThumbnailKey); err != nil {
			return nil, err
		}
		if action != "" && hasFull(a) {
			had[action] = a
		}
	}
	if err := rows.Err(); err != nil || len(had) == 0 {
		return media, err
	}
	out := append([]gm.Media(nil), media...)
	for i, a := range out {
		if k, ok := had[a.ActionMessageID]; ok && !hasFull(a) && a.ActionMessageID != "" {
			out[i].ID, out[i].Key = k.ID, k.Key
			if out[i].ThumbnailID == "" {
				out[i].ThumbnailID, out[i].ThumbnailKey = k.ThumbnailID, k.ThumbnailKey
			}
		}
	}
	return out, nil
}

const msgCols = `m.id, m.conv_id, m.ts, m.sender_id, m.sender_name, m.from_me, m.status, m.raw_status, m.transport, m.text,
  m.subject, m.reply_to_id, m.tmp_id, m.e2ee, m.reactions, m.n_media, m.rev`

// Row is a stored message with the revision of its last change.
type Row struct {
	gm.Message
	Rev int64
}

func (d *DB) scanMessages(ctx context.Context, rows *sql.Rows) ([]Row, error) {
	defer rows.Close()
	var out []Row
	var withMedia []int
	for rows.Next() {
		var r Row
		var ts int64
		var status, reactions string
		var nMedia int
		if err := rows.Scan(&r.ID, &r.ConversationID, &ts, &r.SenderID, &r.SenderName, &r.FromMe, &status, &r.RawStatus,
			&r.Transport, &r.Text, &r.Subject, &r.ReplyToID, &r.TmpID, &r.E2EE, &reactions, &nMedia, &r.Rev); err != nil {
			return nil, err
		}
		r.Timestamp, r.Status = fromMicros(ts), gm.MessageStatus(status)
		if reactions != "" {
			_ = json.Unmarshal([]byte(reactions), &r.Reactions)
		}
		if nMedia > 0 {
			withMedia = append(withMedia, len(out))
		}
		out = append(out, r)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	for _, i := range withMedia {
		media, err := d.attachments(ctx, out[i].ID)
		if err != nil {
			return nil, err
		}
		out[i].Media = media
	}
	return out, nil
}

func (d *DB) attachments(ctx context.Context, msgID string) ([]gm.Media, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT media_id, key, name, mime, size, width, height, thumb_id, thumb_key, action_id
FROM attachments WHERE msg_id = ? ORDER BY idx`, msgID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []gm.Media
	for rows.Next() {
		var a gm.Media
		if err := rows.Scan(&a.ID, &a.Key, &a.Name, &a.MimeType, &a.Size, &a.Width, &a.Height, &a.ThumbnailID, &a.ThumbnailKey, &a.ActionMessageID); err != nil {
			return nil, err
		}
		out = append(out, a)
	}
	return out, rows.Err()
}

// Messages returns up to limit messages of a chat, newest first. With
// beforeTs/beforeID it continues below that message (scrolling up).
func (d *DB) Messages(ctx context.Context, convID string, beforeTs int64, beforeID string, limit int) ([]Row, error) {
	q := `SELECT ` + msgCols + ` FROM messages m WHERE m.conv_id = ?`
	args := []any{convID}
	if beforeTs != 0 {
		q += ` AND (m.ts, m.id) < (?, ?)`
		args = append(args, beforeTs, beforeID)
	}
	rows, err := d.r.QueryContext(ctx, q+` ORDER BY m.ts DESC, m.id DESC LIMIT ?`, append(args, limit)...)
	if err != nil {
		return nil, err
	}
	return d.scanMessages(ctx, rows)
}

// MessagesSince returns every message of a chat at or after a time, newest
// first (the stretch between a search hit and the present).
func (d *DB) MessagesSince(ctx context.Context, convID string, sinceTs int64) ([]Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE m.conv_id = ? AND m.ts >= ? ORDER BY m.ts DESC, m.id DESC`, convID, sinceTs)
	if err != nil {
		return nil, err
	}
	return d.scanMessages(ctx, rows)
}

// MessagesChangedSince returns a chat's messages changed after rev that are
// not older than minTs, newest first.
func (d *DB) MessagesChangedSince(ctx context.Context, convID string, rev, minTs int64) ([]Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE m.conv_id = ? AND m.rev > ? AND m.ts >= ? ORDER BY m.ts DESC, m.id DESC`, convID, rev, minTs)
	if err != nil {
		return nil, err
	}
	return d.scanMessages(ctx, rows)
}

func (d *DB) oneMessage(ctx context.Context, where string, arg any) (*Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE `+where+` LIMIT 1`, arg)
	if err != nil {
		return nil, err
	}
	out, err := d.scanMessages(ctx, rows)
	if err != nil || len(out) == 0 {
		return nil, err
	}
	return &out[0], nil
}

// Message returns one message by id, or nil.
func (d *DB) Message(ctx context.Context, id string) (*Row, error) {
	return d.oneMessage(ctx, `m.id = ?`, id)
}

// MessageByTmpID returns the message the phone echoed for a send, or nil.
func (d *DB) MessageByTmpID(ctx context.Context, tmpID string) (*Row, error) {
	if tmpID == "" {
		return nil, nil
	}
	return d.oneMessage(ctx, `m.tmp_id = ?`, tmpID)
}

// MessageCount is the number of messages stored.
func (d *DB) MessageCount(ctx context.Context) (n int64, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT count(*) FROM messages`).Scan(&n)
	return
}

// MaxRev is the highest revision stored, for continuing the counter after a restart.
func (d *DB) MaxRev(ctx context.Context) (n int64, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT max(coalesce((SELECT max(rev) FROM messages), 0), coalesce((SELECT max(rev) FROM outbox), 0))`).Scan(&n)
	return
}

// ---- search ----

var spaces = regexp.MustCompile(`\s+`)

// FTSQuery turns what the user typed into a safe full-text query: every word
// becomes a quoted prefix term, so quotes, dashes and colons can't break the
// syntax. It returns "" when there is nothing to search for.
func FTSQuery(input string) string {
	var terms []string
	for _, w := range spaces.Split(strings.TrimSpace(input), -1) {
		if strings.IndexFunc(w, func(r rune) bool { return unicode.IsLetter(r) || unicode.IsNumber(r) }) < 0 {
			continue
		}
		terms = append(terms, `"`+strings.ReplaceAll(w, `"`, `""`)+`"*`)
	}
	return strings.Join(terms, " ")
}

// Hit is one search result.
type Hit struct {
	Row
	Snippet string // matches are wrapped in \x01 … \x02
}

// Search finds messages by text, newest first, in all chats or (convID set)
// in one. Messages of deleted chats are left out.
func (d *DB) Search(ctx context.Context, input, convID string, limit int) ([]Hit, error) {
	q := FTSQuery(input)
	if q == "" {
		return nil, nil
	}
	sqlQ := `SELECT ` + msgCols + `, snippet(messages_fts, 0, char(1), char(2), '…', 12)
FROM messages_fts JOIN messages m ON m.rowid = messages_fts.rowid
LEFT JOIN conversations c ON c.id = m.conv_id
WHERE messages_fts MATCH ? AND coalesce(c.deleted, 0) = 0`
	args := []any{q}
	if convID != "" {
		sqlQ += ` AND m.conv_id = ?`
		args = append(args, convID)
	}
	rows, err := d.r.QueryContext(ctx, sqlQ+` ORDER BY m.ts DESC LIMIT ?`, append(args, limit)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Hit
	for rows.Next() {
		var h Hit
		var ts int64
		var status, reactions string
		var nMedia int
		if err := rows.Scan(&h.ID, &h.ConversationID, &ts, &h.SenderID, &h.SenderName, &h.FromMe, &status, &h.RawStatus,
			&h.Transport, &h.Text, &h.Subject, &h.ReplyToID, &h.TmpID, &h.E2EE, &reactions, &nMedia, &h.Rev, &h.Snippet); err != nil {
			return nil, err
		}
		h.Timestamp, h.Status = fromMicros(ts), gm.MessageStatus(status)
		out = append(out, h)
	}
	return out, rows.Err()
}

// SearchIntegrity asks SQLite to check the search index against the
// messages table. It returns an error if they disagree.
func (d *DB) SearchIntegrity(ctx context.Context) error {
	_, err := d.w.ExecContext(ctx, `INSERT INTO messages_fts(messages_fts, rank) VALUES ('integrity-check', 1)`)
	return err
}

// ---- paging through a chat ----

// MessagesAfter returns up to limit messages of a chat newer than the given
// one, oldest first (scrolling down from a search hit).
func (d *DB) MessagesAfter(ctx context.Context, convID string, afterTs int64, afterID string, limit int) ([]Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE m.conv_id = ? AND (m.ts, m.id) > (?, ?)
ORDER BY m.ts, m.id LIMIT ?`, convID, afterTs, afterID, limit)
	if err != nil {
		return nil, err
	}
	return d.scanMessages(ctx, rows)
}

// OldestMessage returns the oldest message stored for a chat, or nil.
func (d *DB) OldestMessage(ctx context.Context, convID string) (*Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE m.conv_id = ? ORDER BY m.ts, m.id LIMIT 1`, convID)
	if err != nil {
		return nil, err
	}
	out, err := d.scanMessages(ctx, rows)
	if err != nil || len(out) == 0 {
		return nil, err
	}
	return &out[0], nil
}

// HasOlder reports whether a chat has a message stored before the given one.
func (d *DB) HasOlder(ctx context.Context, convID string, ts int64, id string) (has bool, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM messages m WHERE m.conv_id = ? AND (m.ts, m.id) < (?, ?))`, convID, ts, id).Scan(&has)
	return
}

// HasNewer reports whether a chat has a message stored after the given one.
func (d *DB) HasNewer(ctx context.Context, convID string, ts int64, id string) (has bool, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM messages m WHERE m.conv_id = ? AND (m.ts, m.id) > (?, ?))`, convID, ts, id).Scan(&has)
	return
}

// HasMessages reports whether anything is stored for a chat.
func (d *DB) HasMessages(ctx context.Context, convID string) (has bool, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM messages WHERE conv_id = ?)`, convID).Scan(&has)
	return
}

// AnyKnown reports whether at least one of these messages is already stored.
func (d *DB) AnyKnown(ctx context.Context, msgs []*gm.Message) (bool, error) {
	for _, m := range msgs {
		var has bool
		if err := d.r.QueryRowContext(ctx, `SELECT EXISTS(SELECT 1 FROM messages WHERE id = ?)`, m.ID).Scan(&has); err != nil || has {
			return has, err
		}
	}
	return false, nil
}

// Micros is a time as the database stores it.
func Micros(t time.Time) int64 { return micros(t) }

// StoreMessages stores the messages that differ from what is already here
// and returns those (changed), and which of them weren't here at all
// (added). Fetching a chat's newest messages again (every time it is
// opened) therefore changes nothing and redraws nothing.
func (d *DB) StoreMessages(ctx context.Context, rev int64, msgs ...*gm.Message) (changed, added []*gm.Message, err error) {
	for _, m := range msgs {
		if m == nil || m.ID == "" {
			continue
		}
		old, err := d.Message(ctx, m.ID)
		if err != nil {
			return nil, nil, err
		}
		if old == nil {
			added = append(added, m)
		}
		if old == nil || !sameMessage(&old.Message, m) {
			changed = append(changed, m)
		}
	}
	if len(changed) == 0 {
		return nil, nil, nil
	}
	return changed, added, d.UpsertMessages(ctx, rev, changed...)
}

// SetReactions replaces a message's reactions (a change made here, shown
// before the phone confirms it).
func (d *DB) SetReactions(ctx context.Context, id string, rev int64, reactions []gm.Reaction) error {
	raw := ""
	if len(reactions) > 0 {
		b, _ := json.Marshal(reactions)
		raw = string(b)
	}
	_, err := d.w.ExecContext(ctx, `UPDATE messages SET reactions = ?, rev = ? WHERE id = ?`, raw, rev, id)
	return err
}

// MarkMessageDeleted records that a message was deleted. The row stays (its
// text leaves the search index) so the change reaches a thread that shows it.
func (d *DB) MarkMessageDeleted(ctx context.Context, id string, rev int64) error {
	_, err := d.w.ExecContext(ctx, `UPDATE messages SET status = 'deleted', rev = ? WHERE id = ?`, rev, id)
	return err
}

// sameMessage reports whether storing m over old would change nothing.
func sameMessage(old, m *gm.Message) bool {
	status, transport := m.Status, m.Transport
	if status == "" {
		status = gm.StatusOther
	}
	if transport == "" {
		transport = "unknown"
	}
	if old.ConversationID != m.ConversationID || micros(old.Timestamp) != micros(m.Timestamp) || old.SenderID != m.SenderID ||
		old.SenderName != m.SenderName || old.FromMe != m.FromMe || old.Status != status || old.RawStatus != m.RawStatus ||
		old.Transport != transport || old.Text != m.Text || old.Subject != m.Subject || old.ReplyToID != m.ReplyToID ||
		old.E2EE != m.E2EE || (m.TmpID != "" && old.TmpID != m.TmpID) || len(old.Media) != len(m.Media) ||
		len(old.Reactions) != len(m.Reactions) {
		return false
	}
	for i, r := range m.Reactions {
		o := old.Reactions[i]
		if o.Emoji != r.Emoji || strings.Join(o.ParticipantIDs, ",") != strings.Join(r.ParticipantIDs, ",") {
			return false
		}
	}
	for i, a := range m.Media {
		o := old.Media[i]
		if o.Name != a.Name || o.MimeType != a.MimeType || o.Size != a.Size || o.Width != a.Width || o.Height != a.Height ||
			o.ActionMessageID != a.ActionMessageID {
			return false
		}
		if !hasFull(a) && hasFull(o) && a.ActionMessageID != "" {
			// A copy without the file: the stored one is kept (see keepFull).
			if a.ThumbnailID != "" && a.ThumbnailID != o.ThumbnailID {
				return false
			}
			continue
		}
		if o.ID != a.ID || string(o.Key) != string(a.Key) || o.ThumbnailID != a.ThumbnailID || string(o.ThumbnailKey) != string(a.ThumbnailKey) {
			return false
		}
	}
	return true
}
