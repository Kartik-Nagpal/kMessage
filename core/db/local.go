package db

import (
	"context"
	"database/sql"
	"sort"
	"time"

	"kmessage/core/gm"
)

// A chat's flags as the user should see them: a change made on this device
// that the phone hasn't been asked for yet wins over what the phone last
// said. (Once the phone has made the change, the chat's own row has it and
// want_sent is 1: what is left in want_* then only keeps older reports from
// undoing it, see UpsertConversations.)
const (
	effUnread   = `coalesce(CASE WHEN l.want_sent = 0 THEN l.want_unread END, c.unread)`
	effMuted    = `coalesce(CASE WHEN l.want_sent = 0 THEN l.want_muted END, c.muted)`
	effArchived = `coalesce(CASE WHEN l.want_sent = 0 THEN l.want_archived END, c.archived)`
	effBlocked  = `coalesce(CASE WHEN l.want_sent = 0 THEN l.want_blocked END, c.blocked)`
	effDeleted  = `coalesce(CASE WHEN l.want_sent = 0 THEN l.want_deleted END, c.deleted)`

	inInbox   = effDeleted + ` = 0 AND ` + effArchived + ` = 0 AND ` + effBlocked + ` = 0`
	inArchive = effDeleted + ` = 0 AND ` + effArchived + ` = 1 AND ` + effBlocked + ` = 0`
	inSpam    = effDeleted + ` = 0 AND ` + effBlocked + ` = 1`
)

// Folder names a list of chats.
type Folder string

const (
	Inbox   Folder = "inbox"
	Archive Folder = "archive"
	Spam    Folder = "spam"
)

func (f Folder) where() string {
	switch f {
	case Archive:
		return inArchive
	case Spam:
		return inSpam
	}
	return inInbox
}

// Chat is a conversation as the user should see it: the phone's copy with
// this device's pending changes applied, plus what only this device knows.
type Chat struct {
	gm.Conversation
	Pin        int    // place among the pins, -1 if not pinned
	Draft      string // text waiting in the composer
	DraftFiles int    // attachments waiting in the composer
}

const chatCols = `c.id, c.name, c.is_group, c.is_rcs, ` + effUnread + `, ` + effMuted + `, c.google_pinned, ` +
	effArchived + `, ` + effBlocked + `, ` + effDeleted + `, c.read_only, c.last_ts, c.last_msg_id, c.preview,
  c.preview_from_me, c.outgoing_id, c.avatar_color, c.group_avatar_url,
  coalesce(l.pin_order, -1), coalesce(l.draft_text, ''),
  (SELECT count(*) FROM draft_attachments a WHERE a.conv_id = c.id)
FROM conversations c LEFT JOIN conv_local l ON l.conv_id = c.id`

func (d *DB) chats(ctx context.Context, where, order string, args ...any) ([]Chat, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+chatCols+` WHERE `+where+` ORDER BY `+order, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Chat
	for rows.Next() {
		var c Chat
		var ts int64
		if err := rows.Scan(&c.ID, &c.Name, &c.IsGroup, &c.IsRCS, &c.Unread, &c.Muted, &c.Pinned, &c.Archived, &c.Blocked,
			&c.Deleted, &c.ReadOnly, &ts, &c.LastMessageID, &c.Preview, &c.PreviewFromMe, &c.OutgoingID, &c.AvatarColor,
			&c.GroupAvatarURL, &c.Pin, &c.Draft, &c.DraftFiles); err != nil {
			return nil, err
		}
		c.LastMessageAt = fromMicros(ts)
		out = append(out, c)
	}
	return out, rows.Err()
}

// withParticipants fills in who is in each chat, with one query for all of
// them (a folder can hold thousands of chats).
func (d *DB) withParticipants(ctx context.Context, chats []Chat) ([]Chat, error) {
	if len(chats) == 0 {
		return chats, nil
	}
	if len(chats) == 1 {
		ps, err := d.participants(ctx, chats[0].ID)
		chats[0].Participants = ps
		return chats, err
	}
	at := make(map[string]int, len(chats))
	for i := range chats {
		at[chats[i].ID] = i
	}
	rows, err := d.r.QueryContext(ctx, `SELECT conv_id, id, name, full_name, number, is_me, coalesce(is_visible, 1), color
FROM participants ORDER BY conv_id, idx`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var conv string
		var p gm.Participant
		if err := rows.Scan(&conv, &p.ID, &p.Name, &p.FullName, &p.Number, &p.IsMe, &p.IsVisible, &p.Color); err != nil {
			return nil, err
		}
		if i, ok := at[conv]; ok {
			chats[i].Participants = append(chats[i].Participants, p)
		}
	}
	return chats, rows.Err()
}

// ChatList returns a folder's chats, newest first. The inbox leaves out
// pinned chats (see PinnedChats).
func (d *DB) ChatList(ctx context.Context, f Folder) ([]Chat, error) {
	where := f.where()
	if f == Inbox {
		where += ` AND l.pin_order IS NULL`
	}
	chats, err := d.chats(ctx, where, `c.last_ts DESC, c.id`)
	if err != nil {
		return nil, err
	}
	return d.withParticipants(ctx, chats)
}

// PinnedChats returns the pinned chats in the device's order.
func (d *DB) PinnedChats(ctx context.Context) ([]Chat, error) {
	chats, err := d.chats(ctx, `l.pin_order IS NOT NULL AND `+effDeleted+` = 0`, `l.pin_order`)
	if err != nil {
		return nil, err
	}
	return d.withParticipants(ctx, chats)
}

// Chat returns one chat, or nil.
func (d *DB) Chat(ctx context.Context, id string) (*Chat, error) {
	chats, err := d.chats(ctx, `c.id = ?`, `c.id`, id)
	if err != nil || len(chats) == 0 {
		return nil, err
	}
	chats, err = d.withParticipants(ctx, chats)
	if err != nil {
		return nil, err
	}
	return &chats[0], nil
}

// UnreadCount is the number of unread inbox chats that aren't muted.
func (d *DB) UnreadCount(ctx context.Context) (n int, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT count(*) FROM conversations c LEFT JOIN conv_local l ON l.conv_id = c.id
WHERE `+inInbox+` AND `+effUnread+` = 1 AND `+effMuted+` = 0`).Scan(&n)
	return
}

// InboxNewerThan returns the ids of inbox chats whose last message is newer
// than t.
func (d *DB) InboxNewerThan(ctx context.Context, t time.Time) ([]string, error) {
	return d.ids(ctx, `SELECT c.id FROM conversations c LEFT JOIN conv_local l ON l.conv_id = c.id
WHERE `+inInbox+` AND c.last_ts > ? ORDER BY c.last_ts DESC`, micros(t))
}

// Behind returns up to limit unread inbox chats with a message newer than
// t, newest first: the chats something arrived in since t.
func (d *DB) Behind(ctx context.Context, t time.Time, limit int) ([]string, error) {
	return d.ids(ctx, `SELECT c.id FROM conversations c LEFT JOIN conv_local l ON l.conv_id = c.id
WHERE `+inInbox+` AND `+effUnread+` = 1 AND c.last_ts > ? ORDER BY c.last_ts DESC LIMIT ?`, micros(t), limit)
}

func (d *DB) ids(ctx context.Context, q string, args ...any) ([]string, error) {
	rows, err := d.r.QueryContext(ctx, q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// ---- changes to the phone's copy made from here ----

// SetUnread records that a chat was read (or not) without waiting for the phone to say so.
func (d *DB) SetUnread(ctx context.Context, id string, unread bool) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conversations SET unread = ? WHERE id = ?`, b2i(unread), id)
	return err
}

// SetName records a chat's new name.
func (d *DB) SetName(ctx context.Context, id, name string) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conversations SET name = ? WHERE id = ?`, name, id)
	return err
}

// MarkDeleted records that the phone no longer has these chats.
func (d *DB) MarkDeleted(ctx context.Context, ids ...string) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		for _, id := range ids {
			if _, err := t.ExecContext(ctx, `UPDATE conversations SET deleted = 1 WHERE id = ?`, id); err != nil {
				return err
			}
			if _, err := t.ExecContext(ctx, `UPDATE conv_local SET pin_order = NULL, pin_local = 0, unpin_local = 0 WHERE conv_id = ?`, id); err != nil {
				return err
			}
		}
		return nil
	})
}

// NewestMessage moves a chat's summary on to a message that just arrived,
// so its row is right before the phone's own update gets here.
func (d *DB) NewestMessage(ctx context.Context, convID string, at time.Time, msgID, preview string, fromMe, unread bool) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conversations SET last_ts = ?, last_msg_id = ?, preview = ?, preview_from_me = ?, unread = ?
WHERE id = ?`, micros(at), msgID, preview, b2i(fromMe), b2i(unread), convID)
	return err
}

// ---- changes waiting for the phone ----

// Want is a change the user made to a chat here. Nil fields are untouched.
type Want struct {
	Muted, Unread, Archived, Blocked, Deleted *bool
}

// PendingWant is a chat with changes the phone hasn't been asked for yet.
type PendingWant struct {
	ConvID string
	Want
	Since int64 // identifies this set of changes: see WantApplied
}

func optBool(p *bool) any {
	if p == nil {
		return nil
	}
	return b2i(*p)
}

// SetWant records a change made here. It shows at once, and survives
// whatever the phone's lists say until the phone has been asked.
//
// since identifies this change (any number that grows with each call): the
// phone's answer is only recorded against the change it was asked for.
func (d *DB) SetWant(ctx context.Context, convID string, w Want, since int64) error {
	_, err := d.w.ExecContext(ctx, `
INSERT INTO conv_local (conv_id, want_muted, want_unread, want_archived, want_blocked, want_deleted, want_since, want_sent)
VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0)
ON CONFLICT(conv_id) DO UPDATE SET
  want_muted    = CASE WHEN want_sent = 1 THEN ?2 ELSE coalesce(?2, want_muted) END,
  want_unread   = CASE WHEN want_sent = 1 THEN ?3 ELSE coalesce(?3, want_unread) END,
  want_archived = CASE WHEN want_sent = 1 THEN ?4 ELSE coalesce(?4, want_archived) END,
  want_blocked  = CASE WHEN want_sent = 1 THEN ?5 ELSE coalesce(?5, want_blocked) END,
  want_deleted  = CASE WHEN want_sent = 1 THEN ?6 ELSE coalesce(?6, want_deleted) END,
  want_since = ?7, want_sent = 0`,
		convID, optBool(w.Muted), optBool(w.Unread), optBool(w.Archived), optBool(w.Blocked), optBool(w.Deleted), since)
	return err
}

const anyWant = `(want_muted IS NOT NULL OR want_unread IS NOT NULL OR want_archived IS NOT NULL
  OR want_blocked IS NOT NULL OR want_deleted IS NOT NULL)`

// PendingWants returns the changes the phone hasn't been asked for, oldest first.
func (d *DB) PendingWants(ctx context.Context) ([]PendingWant, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT conv_id, want_muted, want_unread, want_archived, want_blocked, want_deleted, want_since
FROM conv_local WHERE want_sent = 0 AND `+anyWant+` ORDER BY want_since, conv_id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []PendingWant
	for rows.Next() {
		var p PendingWant
		var f [5]sql.NullBool
		if err := rows.Scan(&p.ConvID, &f[0], &f[1], &f[2], &f[3], &f[4], &p.Since); err != nil {
			return nil, err
		}
		for i, dst := range []**bool{&p.Muted, &p.Unread, &p.Archived, &p.Blocked, &p.Deleted} {
			if f[i].Valid {
				v := f[i].Bool
				*dst = &v
			}
		}
		out = append(out, p)
	}
	return out, rows.Err()
}

// WantApplied records that the phone did what was asked, at moment `at` on
// the counter UpsertConversations' asOf uses: the chat's own row takes the
// new values, and reports asked for before `at` can't undo them. It does
// nothing, and returns false, if the user changed the chat again since
// `since`.
func (d *DB) WantApplied(ctx context.Context, convID string, since, at int64) (applied bool, err error) {
	err = d.tx(ctx, func(t *sql.Tx) error {
		res, err := t.ExecContext(ctx, `UPDATE conv_local SET want_sent = 1, want_since = ? WHERE conv_id = ? AND want_since = ? AND want_sent = 0`,
			at, convID, since)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return nil
		}
		applied = true
		_, err = t.ExecContext(ctx, `UPDATE conversations SET
  muted    = coalesce((SELECT want_muted    FROM conv_local WHERE conv_id = ?1), muted),
  unread   = coalesce((SELECT want_unread   FROM conv_local WHERE conv_id = ?1), unread),
  archived = coalesce((SELECT want_archived FROM conv_local WHERE conv_id = ?1), archived),
  blocked  = coalesce((SELECT want_blocked  FROM conv_local WHERE conv_id = ?1), blocked),
  deleted  = coalesce((SELECT want_deleted  FROM conv_local WHERE conv_id = ?1), deleted)
WHERE id = ?1`, convID)
		return err
	})
	return
}

const clearWants = `want_muted = NULL, want_unread = NULL, want_archived = NULL, want_blocked = NULL, want_deleted = NULL, want_since = 0, want_sent = 0`

// ClearWants forgets a chat's pending changes (the phone refused them),
// unless the user has changed the chat again since `since`.
func (d *DB) ClearWants(ctx context.Context, convID string, since int64) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conv_local SET `+clearWants+` WHERE conv_id = ? AND want_since = ? AND want_sent = 0`, convID, since)
	return err
}

// ClearWantUnread forgets a pending read/unread change: a new message has
// made it out of date.
func (d *DB) ClearWantUnread(ctx context.Context, convID string) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conv_local SET want_unread = NULL WHERE conv_id = ? AND want_unread IS NOT NULL`, convID)
	return err
}

// DropSentWants forgets every change the phone has carried out (at startup:
// no report from an earlier run is still on its way to undo one).
func (d *DB) DropSentWants(ctx context.Context) error {
	_, err := d.w.ExecContext(ctx, `UPDATE conv_local SET `+clearWants+` WHERE want_sent = 1`)
	return err
}

// ---- pins ----

// MaxPins is how many chats can be pinned.
const MaxPins = 9

// Pins is which chats are pinned here. Google decides which chats are
// pinned; this device keeps the order, and two kinds of exception: chats
// pinned only here, and chats unpinned here though the phone has them pinned.
type Pins struct {
	Order      []string
	LocalOnly  map[string]bool
	LocalUnpin map[string]bool
}

// Has reports whether a chat is pinned.
func (p *Pins) Has(id string) bool {
	for _, x := range p.Order {
		if x == id {
			return true
		}
	}
	return false
}

// Remove unpins a chat and reports whether it was pinned.
func (p *Pins) Remove(id string) bool {
	for i, x := range p.Order {
		if x == id {
			p.Order = append(p.Order[:i:i], p.Order[i+1:]...)
			return true
		}
	}
	return false
}

// Merge applies what the phone says about these chats. A pin is only removed
// when its chat is actually seen unpinned (being absent from a list proves
// nothing), and never for a chat pinned only here. It reports whether
// anything changed.
func (p *Pins) Merge(seen []*gm.Conversation) (changed bool) {
	for _, c := range seen {
		if c == nil || c.ID == "" {
			continue
		}
		if c.Pinned {
			if p.LocalOnly[c.ID] {
				delete(p.LocalOnly, c.ID)
				changed = true
			}
			if p.LocalUnpin[c.ID] {
				continue // unpinned here; that stands
			}
			if !p.Has(c.ID) && !c.Deleted {
				p.Order = append(p.Order, c.ID)
				changed = true
			}
			continue
		}
		// The phone agrees it's unpinned: the local exception is no longer needed.
		if p.LocalUnpin[c.ID] {
			delete(p.LocalUnpin, c.ID)
			changed = true
		}
		if !p.LocalOnly[c.ID] && p.Remove(c.ID) {
			changed = true
		}
	}
	return changed
}

// UpdatePins loads the pins, lets change alter them, and stores them if it
// reports a change (or returns an error, in which case nothing is stored).
func (d *DB) UpdatePins(ctx context.Context, change func(*Pins) (bool, error)) (changed bool, err error) {
	err = d.tx(ctx, func(t *sql.Tx) error {
		p := Pins{LocalOnly: map[string]bool{}, LocalUnpin: map[string]bool{}}
		rows, err := t.QueryContext(ctx, `SELECT conv_id, pin_order, pin_local, unpin_local FROM conv_local
WHERE pin_order IS NOT NULL OR pin_local = 1 OR unpin_local = 1`)
		if err != nil {
			return err
		}
		type placed struct {
			id    string
			order int64
		}
		var order []placed
		for rows.Next() {
			var id string
			var ord sql.NullInt64
			var local, unpin bool
			if err := rows.Scan(&id, &ord, &local, &unpin); err != nil {
				rows.Close()
				return err
			}
			if ord.Valid {
				order = append(order, placed{id, ord.Int64})
				if local {
					p.LocalOnly[id] = true
				}
			}
			if unpin {
				p.LocalUnpin[id] = true
			}
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		sort.SliceStable(order, func(i, j int) bool { return order[i].order < order[j].order })
		for _, o := range order {
			p.Order = append(p.Order, o.id)
		}
		if changed, err = change(&p); err != nil || !changed {
			return err
		}
		if _, err := t.ExecContext(ctx, `UPDATE conv_local SET pin_order = NULL, pin_local = 0, unpin_local = 0
WHERE pin_order IS NOT NULL OR pin_local = 1 OR unpin_local = 1`); err != nil {
			return err
		}
		for i, id := range p.Order {
			if _, err := t.ExecContext(ctx, `INSERT INTO conv_local (conv_id, pin_order, pin_local) VALUES (?, ?, ?)
ON CONFLICT(conv_id) DO UPDATE SET pin_order = excluded.pin_order, pin_local = excluded.pin_local`, id, i, b2i(p.LocalOnly[id])); err != nil {
				return err
			}
		}
		for id := range p.LocalUnpin {
			if _, err := t.ExecContext(ctx, `INSERT INTO conv_local (conv_id, unpin_local) VALUES (?, 1)
ON CONFLICT(conv_id) DO UPDATE SET unpin_local = 1`, id); err != nil {
				return err
			}
		}
		return nil
	})
	return
}

// ---- how much of a chat's history is here ----

// HistoryDone reports whether a chat's history has been downloaded to its start.
func (d *DB) HistoryDone(ctx context.Context, convID string) (done bool, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT done FROM sync_state WHERE conv_id = ?`, convID).Scan(&done)
	if err == sql.ErrNoRows {
		return false, nil
	}
	return
}

// ---- Mark as Read taps waiting for the connection ----

// AddPendingRead records that a chat should be marked read.
func (d *DB) AddPendingRead(ctx context.Context, convID string, at time.Time) error {
	_, err := d.w.ExecContext(ctx, `INSERT OR IGNORE INTO pending_reads (conv_id, created_at) VALUES (?, ?)`, convID, micros(at))
	return err
}

// PendingReads returns the chats waiting to be marked read, oldest first.
func (d *DB) PendingReads(ctx context.Context) ([]string, error) {
	return d.ids(ctx, `SELECT conv_id FROM pending_reads ORDER BY created_at, conv_id`)
}

// DonePendingRead forgets a chat's waiting Mark as Read.
func (d *DB) DonePendingRead(ctx context.Context, convID string) error {
	_, err := d.w.ExecContext(ctx, `DELETE FROM pending_reads WHERE conv_id = ?`, convID)
	return err
}

// UnreadIDs returns the chats the phone last reported as unread.
func (d *DB) UnreadIDs(ctx context.Context) (map[string]bool, error) {
	ids, err := d.ids(ctx, `SELECT id FROM conversations WHERE unread = 1`)
	out := make(map[string]bool, len(ids))
	for _, id := range ids {
		out[id] = true
	}
	return out, err
}

// Sync is how much of one chat's history is here.
type Sync struct {
	ConvID  string
	TailID  string // where to continue towards the start ("" before the first page)
	TailTs  int64
	Done    bool  // the start of the chat has been reached
	HeadTs  int64 // newest message time fetched from the top (µs)
	Fetched int64
}

// SyncStates returns the history state of every chat that has one.
func (d *DB) SyncStates(ctx context.Context) (map[string]*Sync, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT conv_id, tail_id, tail_ts, done, head_ts, fetched FROM sync_state`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]*Sync{}
	for rows.Next() {
		var s Sync
		if err := rows.Scan(&s.ConvID, &s.TailID, &s.TailTs, &s.Done, &s.HeadTs, &s.Fetched); err != nil {
			return nil, err
		}
		out[s.ConvID] = &s
	}
	return out, rows.Err()
}

// SaveSync stores a chat's history state.
func (d *DB) SaveSync(ctx context.Context, s *Sync) error {
	_, err := d.w.ExecContext(ctx, `INSERT INTO sync_state (conv_id, tail_id, tail_ts, done, head_ts, fetched) VALUES (?,?,?,?,?,?)
ON CONFLICT(conv_id) DO UPDATE SET tail_id = excluded.tail_id, tail_ts = excluded.tail_ts, done = excluded.done,
  head_ts = excluded.head_ts, fetched = excluded.fetched`, s.ConvID, s.TailID, s.TailTs, b2i(s.Done), s.HeadTs, s.Fetched)
	return err
}
