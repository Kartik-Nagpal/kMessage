package db

import (
	"context"
	"database/sql"
	"time"

	"kmessage/core/gm"
)

// AllChats returns every chat that isn't deleted, newest first, with
// participants (for search and the contact list).
func (d *DB) AllChats(ctx context.Context) ([]Chat, error) {
	chats, err := d.chats(ctx, effDeleted+` = 0`, `c.last_ts DESC, c.id`)
	if err != nil {
		return nil, err
	}
	return d.withParticipants(ctx, chats)
}

// ---- what was shared in a chat ----

// Shared is one attachment of one message.
type Shared struct {
	Row
	Index int
}

const notGone = `m.status NOT IN ('tombstone', 'deleted')`

// SharedAttachments returns a chat's attachments, newest first: pictures
// and videos (media true) or everything else.
func (d *DB) SharedAttachments(ctx context.Context, convID string, media bool, limit, offset int) ([]Shared, error) {
	kind := `(a.mime LIKE 'image/%' OR a.mime LIKE 'video/%')`
	if !media {
		kind = `NOT ` + kind
	}
	rows, err := d.r.QueryContext(ctx, `SELECT a.msg_id, a.idx FROM attachments a JOIN messages m ON m.id = a.msg_id
WHERE a.conv_id = ? AND `+kind+` AND `+notGone+` ORDER BY a.ts DESC, a.msg_id DESC, a.idx LIMIT ? OFFSET ?`, convID, limit, offset)
	if err != nil {
		return nil, err
	}
	type ref struct {
		id  string
		idx int
	}
	var refs []ref
	for rows.Next() {
		var r ref
		if err := rows.Scan(&r.id, &r.idx); err != nil {
			rows.Close()
			return nil, err
		}
		refs = append(refs, r)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, err
	}
	out := make([]Shared, 0, len(refs))
	cache := map[string]*Row{}
	for _, r := range refs {
		m := cache[r.id]
		if m == nil {
			if m, err = d.Message(ctx, r.id); err != nil {
				return nil, err
			}
			cache[r.id] = m
		}
		if m != nil && r.idx < len(m.Media) {
			out = append(out, Shared{Row: *m, Index: r.idx})
		}
	}
	return out, nil
}

// LinkCandidates returns a chat's messages whose text may hold a link or an
// email address (a dot or an @ between non-spaces), newest first. The
// caller runs the real link finder over them.
func (d *DB) LinkCandidates(ctx context.Context, convID string, limit, offset int) ([]Row, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+msgCols+` FROM messages m WHERE m.conv_id = ?
  AND (m.text GLOB '*[^ ].[^ ]*' OR m.text GLOB '*[^ ]@[^ ]*') AND `+notGone+`
ORDER BY m.ts DESC, m.id DESC LIMIT ? OFFSET ?`, convID, limit, offset)
	if err != nil {
		return nil, err
	}
	return d.scanMessages(ctx, rows)
}

// ---- contacts ----

// Contacts returns the phone's contacts as last fetched: all of them, and
// the frequent ones.
func (d *DB) Contacts(ctx context.Context) (all, top []gm.Contact, err error) {
	rows, err := d.r.QueryContext(ctx, `SELECT top, name, number, participant_id, color FROM contacts ORDER BY idx`)
	if err != nil {
		return nil, nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var isTop bool
		var c gm.Contact
		if err := rows.Scan(&isTop, &c.Name, &c.Number, &c.ParticipantID, &c.Color); err != nil {
			return nil, nil, err
		}
		if isTop {
			top = append(top, c)
		} else {
			all = append(all, c)
		}
	}
	return all, top, rows.Err()
}

// SetContacts replaces the stored contacts and notes when they were fetched.
func (d *DB) SetContacts(ctx context.Context, all, top []gm.Contact, at time.Time) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		if _, err := t.ExecContext(ctx, `DELETE FROM contacts`); err != nil {
			return err
		}
		put := func(list []gm.Contact, top int) error {
			for _, c := range list {
				if _, err := t.ExecContext(ctx, `INSERT INTO contacts (top, name, number, participant_id, color) VALUES (?,?,?,?,?)`,
					top, c.Name, c.Number, c.ParticipantID, c.Color); err != nil {
					return err
				}
			}
			return nil
		}
		if err := put(all, 0); err != nil {
			return err
		}
		if err := put(top, 1); err != nil {
			return err
		}
		_, err := t.ExecContext(ctx, `INSERT INTO kv (key, value) VALUES ('contacts_fetched_at', ?)
ON CONFLICT(key) DO UPDATE SET value = excluded.value`, sprintf("%d", at.UnixMicro()))
		return err
	})
}

// ---- contact and group pictures ----

// AvatarsChecked returns when each picture was last asked for (ms since 1970).
func (d *DB) AvatarsChecked(ctx context.Context) (map[string]int64, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT key, checked_ms FROM avatars`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]int64{}
	for rows.Next() {
		var k string
		var ms int64
		if err := rows.Scan(&k, &ms); err != nil {
			return nil, err
		}
		out[k] = ms
	}
	return out, rows.Err()
}

// SetAvatarsChecked records when pictures were asked for.
func (d *DB) SetAvatarsChecked(ctx context.Context, checked map[string]int64) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		for k, ms := range checked {
			if _, err := t.ExecContext(ctx, `INSERT INTO avatars (key, checked_ms) VALUES (?, ?)
ON CONFLICT(key) DO UPDATE SET checked_ms = excluded.checked_ms`, k, ms); err != nil {
				return err
			}
		}
		return nil
	})
}

// ---- files in the drafts folder ----

// FilesInUse returns every file a draft or an outgoing message refers to.
func (d *DB) FilesInUse(ctx context.Context) ([]string, error) {
	return d.ids(ctx, `SELECT path FROM draft_attachments UNION SELECT file_path FROM outbox WHERE file_path != ''`)
}
