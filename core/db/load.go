package db

import (
	"context"
	"database/sql"

	"kmessage/core/gm"
)

// Loader writes rows in bulk into a new database (the one-time import of
// the old cache). It skips the per-row search triggers and builds the search
// index once at the end, which is many times faster for 150,000 messages.
type Loader struct {
	ctx context.Context
	t   *sql.Tx
}

// BulkLoad runs fn inside one transaction with the search triggers off, then
// builds the search index and puts the triggers back. If fn fails nothing is
// written.
func (d *DB) BulkLoad(ctx context.Context, fn func(*Loader) error) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		for _, name := range []string{"messages_fts_insert", "messages_fts_delete", "messages_fts_update"} {
			if _, err := t.ExecContext(ctx, `DROP TRIGGER IF EXISTS `+name); err != nil {
				return err
			}
		}
		if err := fn(&Loader{ctx: ctx, t: t}); err != nil {
			return err
		}
		if _, err := t.ExecContext(ctx, `INSERT INTO messages_fts(messages_fts) VALUES ('rebuild')`); err != nil {
			return err
		}
		_, err := t.ExecContext(ctx, ftsTriggers)
		return err
	})
}

// Conversation stores a chat. visibleKnown false records that the old data
// didn't say which participants are visible.
func (l *Loader) Conversation(c *gm.Conversation, visibleKnown bool) error {
	_, err := l.t.ExecContext(l.ctx, `
INSERT OR REPLACE INTO conversations (id, name, is_group, is_rcs, unread, muted, google_pinned, archived, blocked, deleted,
  read_only, last_ts, last_msg_id, preview, preview_from_me, outgoing_id, avatar_color, group_avatar_url)
VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`, c.ID, c.Name, b2i(c.IsGroup), b2i(c.IsRCS), b2i(c.Unread), b2i(c.Muted),
		b2i(c.Pinned), b2i(c.Archived), b2i(c.Blocked), b2i(c.Deleted), b2i(c.ReadOnly), micros(c.LastMessageAt),
		c.LastMessageID, c.Preview, b2i(c.PreviewFromMe), c.OutgoingID, c.AvatarColor, c.GroupAvatarURL)
	if err != nil {
		return err
	}
	var known []bool
	if !visibleKnown {
		known = make([]bool, len(c.Participants))
	}
	return putParticipants(l.ctx, l.t, c.ID, c.Participants, known)
}

// Messages stores messages with revision rev.
func (l *Loader) Messages(rev int64, msgs ...*gm.Message) error {
	return upsertMessages(l.ctx, l.t, rev, msgs)
}

// Exec runs one statement of the import (device-only tables).
func (l *Loader) Exec(query string, args ...any) error {
	_, err := l.t.ExecContext(l.ctx, query, args...)
	return err
}

// Compact folds the write-ahead log into the database file so the database
// is a single file that can be renamed into place.
func (d *DB) Compact(ctx context.Context) error {
	if _, err := d.w.ExecContext(ctx, `PRAGMA wal_checkpoint(TRUNCATE)`); err != nil {
		return err
	}
	return nil
}
