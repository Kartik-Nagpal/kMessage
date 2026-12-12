package db

import (
	"context"
	"database/sql"
	"time"

	"kmessage/core/gm"
)

func b2i(b bool) int {
	if b {
		return 1
	}
	return 0
}

func micros(t time.Time) int64 {
	if t.IsZero() {
		return 0
	}
	return t.UnixMicro()
}

func fromMicros(us int64) time.Time {
	if us == 0 {
		return time.Time{}
	}
	return time.UnixMicro(us).UTC()
}

// Fresh is the asOf of a report that nothing can be newer than.
const Fresh = int64(1<<63 - 1)

// keepSent is the new value of a flag when the phone reports a chat: what
// the phone says, unless the report was asked for (asOf, parameter 19)
// before the phone carried out a change to that flag made here. Then the
// changed value stands: the report is older than the change.
func keepSent(col string) string {
	return `coalesce((SELECT want_` + col + ` FROM conv_local WHERE conv_id = excluded.id AND want_sent = 1 AND want_since > ?19), excluded.` + col + `)`
}

// UpsertConversations stores chats as the phone reports them. asOf says
// when the report was asked for, on the same counter WantApplied uses: a
// list takes a second or more to come back, and one asked for before a
// change made here must not undo it, however late it arrives. A report
// asked for after the change is the phone's word.
func (d *DB) UpsertConversations(ctx context.Context, asOf int64, convs ...*gm.Conversation) error {
	if len(convs) == 0 {
		return nil
	}
	return d.tx(ctx, func(t *sql.Tx) error {
		up, err := t.PrepareContext(ctx, `
INSERT INTO conversations (id, name, is_group, is_rcs, unread, muted, google_pinned, archived, blocked, deleted,
  read_only, last_ts, last_msg_id, preview, preview_from_me, outgoing_id, avatar_color, group_avatar_url)
VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,?17,?18)
ON CONFLICT(id) DO UPDATE SET name=excluded.name, is_group=excluded.is_group, is_rcs=excluded.is_rcs,
  unread=`+keepSent("unread")+`, muted=`+keepSent("muted")+`, google_pinned=excluded.google_pinned,
  archived=`+keepSent("archived")+`, blocked=`+keepSent("blocked")+`, deleted=`+keepSent("deleted")+`,
  read_only=excluded.read_only, last_ts=excluded.last_ts,
  last_msg_id=excluded.last_msg_id, preview=excluded.preview, preview_from_me=excluded.preview_from_me,
  outgoing_id=excluded.outgoing_id, avatar_color=excluded.avatar_color, group_avatar_url=excluded.group_avatar_url`)
		if err != nil {
			return err
		}
		defer up.Close()
		for _, c := range convs {
			if c == nil || c.ID == "" {
				continue
			}
			if _, err := up.ExecContext(ctx, c.ID, c.Name, b2i(c.IsGroup), b2i(c.IsRCS), b2i(c.Unread), b2i(c.Muted),
				b2i(c.Pinned), b2i(c.Archived), b2i(c.Blocked), b2i(c.Deleted), b2i(c.ReadOnly), micros(c.LastMessageAt),
				c.LastMessageID, c.Preview, b2i(c.PreviewFromMe), c.OutgoingID, c.AvatarColor, c.GroupAvatarURL, asOf); err != nil {
				return err
			}
			// A pushed update can come without the participant list; keep the one we have.
			if len(c.Participants) > 0 {
				if err := putParticipants(ctx, t, c.ID, c.Participants, nil); err != nil {
					return err
				}
			}
		}
		return nil
	})
}

// putParticipants replaces a chat's participant list. visible, if given,
// says per participant whether visibility is known (the importer doesn't know).
func putParticipants(ctx context.Context, t *sql.Tx, convID string, ps []gm.Participant, visibleKnown []bool) error {
	if _, err := t.ExecContext(ctx, `DELETE FROM participants WHERE conv_id = ?`, convID); err != nil {
		return err
	}
	for i, p := range ps {
		var vis any = b2i(p.IsVisible)
		if visibleKnown != nil && !visibleKnown[i] {
			vis = nil
		}
		if _, err := t.ExecContext(ctx, `INSERT INTO participants (conv_id, idx, id, name, full_name, number, is_me, is_visible, color)
VALUES (?,?,?,?,?,?,?,?,?)`, convID, i, p.ID, p.Name, p.FullName, p.Number, b2i(p.IsMe), vis, p.Color); err != nil {
			return err
		}
	}
	return nil
}

const convCols = `c.id, c.name, c.is_group, c.is_rcs, c.unread, c.muted, c.google_pinned, c.archived, c.blocked, c.deleted,
  c.read_only, c.last_ts, c.last_msg_id, c.preview, c.preview_from_me, c.outgoing_id, c.avatar_color, c.group_avatar_url`

func scanConv(row interface{ Scan(...any) error }) (*gm.Conversation, error) {
	var c gm.Conversation
	var ts int64
	err := row.Scan(&c.ID, &c.Name, &c.IsGroup, &c.IsRCS, &c.Unread, &c.Muted, &c.Pinned, &c.Archived, &c.Blocked, &c.Deleted,
		&c.ReadOnly, &ts, &c.LastMessageID, &c.Preview, &c.PreviewFromMe, &c.OutgoingID, &c.AvatarColor, &c.GroupAvatarURL)
	c.LastMessageAt = fromMicros(ts)
	return &c, err
}

// Conversation returns a chat as the phone last reported it, with its
// participants, or nil if there is none.
func (d *DB) Conversation(ctx context.Context, id string) (*gm.Conversation, error) {
	c, err := scanConv(d.r.QueryRowContext(ctx, `SELECT `+convCols+` FROM conversations c WHERE c.id = ?`, id))
	if err == sql.ErrNoRows {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	c.Participants, err = d.participants(ctx, id)
	return c, err
}

func (d *DB) participants(ctx context.Context, convID string) ([]gm.Participant, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT id, name, full_name, number, is_me, coalesce(is_visible, 1), color
FROM participants WHERE conv_id = ? ORDER BY idx`, convID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []gm.Participant
	for rows.Next() {
		var p gm.Participant
		if err := rows.Scan(&p.ID, &p.Name, &p.FullName, &p.Number, &p.IsMe, &p.IsVisible, &p.Color); err != nil {
			return nil, err
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// ConversationCount is the number of chats stored.
func (d *DB) ConversationCount(ctx context.Context) (n int64, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT count(*) FROM conversations`).Scan(&n)
	return
}

// ---- kv ----

// KV reads a stored value; ok is false when there is none.
func (d *DB) KV(ctx context.Context, key string) (value string, ok bool, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT value FROM kv WHERE key = ?`, key).Scan(&value)
	if err == sql.ErrNoRows {
		return "", false, nil
	}
	return value, err == nil, err
}

// SetKV stores a value.
func (d *DB) SetKV(ctx context.Context, key, value string) error {
	_, err := d.w.ExecContext(ctx, `INSERT INTO kv (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value`, key, value)
	return err
}
