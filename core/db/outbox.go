package db

import (
	"context"
	"database/sql"
	"time"
)

// Outbox states. A message waits as queued (now, or until SendAt), is
// sending while the request to the phone is out, accepted once the phone
// has answered, and leaves the outbox when the phone's own copy of it
// arrives. One the phone refused, or that never got confirmed, is failed
// and stays for Try Again or Delete.
const (
	OutQueued   = "queued"
	OutSending  = "sending"
	OutAccepted = "accepted"
	OutFailed   = "failed"
)

// Out is one message on its way out.
type Out struct {
	ID        int64 // also the order within a chat
	TmpID     string
	ConvID    string
	Text      string
	FilePath  string
	FileName  string
	MIME      string
	ReplyToID string
	State     string
	SendAt    time.Time // zero: as soon as possible
	Held      bool      // came due long ago or while kMessage wasn't running: waits for Send Now / Discard
	Error     string
	CreatedAt time.Time
	QueuedAt  time.Time // since when it has been due to go out
	// AcceptedAt is when the phone answered the send (zero before that).
	AcceptedAt time.Time
}

// Scheduled reports whether the message is waiting for its time.
func (o *Out) Scheduled() bool { return o.State == OutQueued && !o.SendAt.IsZero() }

const outCols = `id, tmp_id, conv_id, text, file_path, file_name, mime, reply_to_id, state, coalesce(send_at, 0), held, error,
  created_at, queued_at, coalesce(accepted_at, 0)`

func scanOut(rows *sql.Rows) ([]Out, error) {
	defer rows.Close()
	var out []Out
	for rows.Next() {
		var o Out
		var sendAt, created, queued, accepted int64
		if err := rows.Scan(&o.ID, &o.TmpID, &o.ConvID, &o.Text, &o.FilePath, &o.FileName, &o.MIME, &o.ReplyToID, &o.State,
			&sendAt, &o.Held, &o.Error, &created, &queued, &accepted); err != nil {
			return nil, err
		}
		o.SendAt, o.CreatedAt, o.QueuedAt, o.AcceptedAt = fromMicros(sendAt), fromMicros(created), fromMicros(queued), fromMicros(accepted)
		out = append(out, o)
	}
	return out, rows.Err()
}

func (d *DB) outbox(ctx context.Context, where string, args ...any) ([]Out, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT `+outCols+` FROM outbox WHERE `+where, args...)
	if err != nil {
		return nil, err
	}
	return scanOut(rows)
}

// Outbox returns a chat's outgoing messages, oldest first.
func (d *DB) Outbox(ctx context.Context, convID string) ([]Out, error) {
	return d.outbox(ctx, `conv_id = ? ORDER BY id`, convID)
}

// OutboxAll returns every outgoing message, oldest first.
func (d *DB) OutboxAll(ctx context.Context) ([]Out, error) {
	return d.outbox(ctx, `1 ORDER BY id`)
}

// OutboxCount is the number of outgoing messages.
func (d *DB) OutboxCount(ctx context.Context) (n int, err error) {
	err = d.r.QueryRowContext(ctx, `SELECT count(*) FROM outbox`).Scan(&n)
	return
}

// OutByTmpID returns the outgoing message with that id, or nil.
func (d *DB) OutByTmpID(ctx context.Context, tmpID string) (*Out, error) {
	rows, err := d.outbox(ctx, `tmp_id = ?`, tmpID)
	if err != nil || len(rows) == 0 {
		return nil, err
	}
	return &rows[0], nil
}

// AddOutbox queues messages, in order. With clearDraft the chat's draft
// (which they were made from) is emptied in the same step, so a crash
// can neither lose the draft nor send it twice.
func (d *DB) AddOutbox(ctx context.Context, clearDraft string, rows ...Out) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		for _, o := range rows {
			var sendAt any
			if !o.SendAt.IsZero() {
				sendAt = micros(o.SendAt)
			}
			if _, err := t.ExecContext(ctx, `INSERT INTO outbox (tmp_id, conv_id, text, file_path, file_name, mime, reply_to_id, state, send_at,
  created_at, queued_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)`, o.TmpID, o.ConvID, o.Text, o.FilePath, o.FileName, o.MIME, o.ReplyToID,
				OutQueued, sendAt, micros(o.CreatedAt), micros(o.QueuedAt)); err != nil {
				return err
			}
		}
		if clearDraft == "" {
			return nil
		}
		if _, err := t.ExecContext(ctx, `UPDATE conv_local SET draft_text = '', draft_reply_to = '' WHERE conv_id = ?`, clearDraft); err != nil {
			return err
		}
		_, err := t.ExecContext(ctx, `DELETE FROM draft_attachments WHERE conv_id = ?`, clearDraft)
		return err
	})
}

func (d *DB) outExec(ctx context.Context, q string, args ...any) (bool, error) {
	res, err := d.w.ExecContext(ctx, q, args...)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

// NextDue returns the message of a chat that should go out next: the one
// that has been due longest among those queued (a scheduled message since
// its time, any other since it was sent; then in the order they were made).
// Nothing is due while a message of the chat is still being sent: a chat's
// messages go one at a time.
func (d *DB) NextDue(ctx context.Context, convID string, now time.Time) (*Out, error) {
	rows, err := d.outbox(ctx, `conv_id = ?1 AND state = 'queued' AND held = 0 AND (send_at IS NULL OR send_at <= ?2)
  AND NOT EXISTS (SELECT 1 FROM outbox s WHERE s.conv_id = ?1 AND s.state = 'sending')
ORDER BY coalesce(send_at, queued_at), id LIMIT 1`, convID, micros(now))
	if err != nil || len(rows) == 0 {
		return nil, err
	}
	return &rows[0], nil
}

// ChatsDue returns the chats that have a message due to go out.
func (d *DB) ChatsDue(ctx context.Context, now time.Time) ([]string, error) {
	return d.ids(ctx, `SELECT DISTINCT conv_id FROM outbox WHERE state = 'queued' AND held = 0 AND (send_at IS NULL OR send_at <= ?)`, micros(now))
}

// NextSendAt is when the next scheduled message comes due (zero: none).
func (d *DB) NextSendAt(ctx context.Context) (time.Time, error) {
	var us sql.NullInt64
	err := d.r.QueryRowContext(ctx, `SELECT min(send_at) FROM outbox WHERE state = 'queued' AND held = 0 AND send_at IS NOT NULL`).Scan(&us)
	return fromMicros(us.Int64), err
}

// ClaimOut takes a queued message for sending. It reports false when the
// message is no longer queued (sent already, discarded, or taken by another
// caller): one row can never be sent twice.
func (d *DB) ClaimOut(ctx context.Context, id int64, now time.Time) (bool, error) {
	return d.outExec(ctx, `UPDATE outbox SET state = 'sending', send_at = NULL, queued_at = CASE WHEN send_at IS NULL THEN queued_at ELSE ?2 END
WHERE id = ?1 AND state = 'queued'`, id, micros(now))
}

// OutAcceptedAt records that the phone answered the send.
func (d *DB) OutAcceptedAt(ctx context.Context, id int64, at time.Time) (bool, error) {
	return d.outExec(ctx, `UPDATE outbox SET state = 'accepted', accepted_at = ? WHERE id = ? AND state = 'sending'`, micros(at), id)
}

// FailOut marks a message not delivered, with the reason. It leaves
// messages alone that are in none of the given states.
func (d *DB) FailOut(ctx context.Context, id int64, reason string, from ...string) (bool, error) {
	q := `UPDATE outbox SET state = 'failed', error = ?, send_at = NULL, held = 0 WHERE id = ? AND state IN (''`
	args := []any{reason, id}
	for _, s := range from {
		q += `,?`
		args = append(args, s)
	}
	return d.outExec(ctx, q+`)`, args...)
}

// HoldOut sets a scheduled message aside for the user to decide about.
func (d *DB) HoldOut(ctx context.Context, id int64) (bool, error) {
	return d.outExec(ctx, `UPDATE outbox SET held = 1 WHERE id = ? AND state = 'queued' AND held = 0`, id)
}

// SendOutNow makes a scheduled or held message due at once.
func (d *DB) SendOutNow(ctx context.Context, id int64, now time.Time) (bool, error) {
	return d.outExec(ctx, `UPDATE outbox SET send_at = NULL, held = 0, queued_at = ? WHERE id = ? AND state = 'queued'`, micros(now), id)
}

// DeleteOut removes a message from the outbox if it is in one of the given states.
func (d *DB) DeleteOut(ctx context.Context, id int64, from ...string) (bool, error) {
	q := `DELETE FROM outbox WHERE id = ? AND state IN (''`
	args := []any{id}
	for _, s := range from {
		q += `,?`
		args = append(args, s)
	}
	return d.outExec(ctx, q+`)`, args...)
}

// ConfirmOut records that the phone's copy (msgID) of an outgoing message
// has arrived: the message leaves the outbox, the phone's copy takes its
// tmp id (so its bubble stays the same bubble), and a file it was sent from
// stays attached to it.
func (d *DB) ConfirmOut(ctx context.Context, o *Out, msgID string) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		if _, err := t.ExecContext(ctx, `DELETE FROM outbox WHERE id = ?`, o.ID); err != nil {
			return err
		}
		if _, err := t.ExecContext(ctx, `UPDATE messages SET tmp_id = ? WHERE id = ? AND tmp_id = ''`, o.TmpID, msgID); err != nil {
			return err
		}
		if o.FilePath == "" {
			return nil
		}
		_, err := t.ExecContext(ctx, `INSERT OR REPLACE INTO local_files (msg_id, idx, path) VALUES (?, 0, ?)`, msgID, o.FilePath)
		return err
	})
}

// LocalFiles returns the files on this device that attachments of these
// messages were sent from: message id -> attachment index -> path.
func (d *DB) LocalFiles(ctx context.Context, convID string) (map[string]map[int]string, error) {
	rows, err := d.r.QueryContext(ctx, `SELECT f.msg_id, f.idx, f.path FROM local_files f JOIN messages m ON m.id = f.msg_id WHERE m.conv_id = ?`, convID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]map[int]string{}
	for rows.Next() {
		var id, path string
		var idx int
		if err := rows.Scan(&id, &idx, &path); err != nil {
			return nil, err
		}
		if out[id] == nil {
			out[id] = map[int]string{}
		}
		out[id][idx] = path
	}
	return out, rows.Err()
}

// ---- drafts ----

// Draft is what is waiting in a chat's composer.
type Draft struct {
	Text      string
	ReplyToID string
	Files     []string
}

// Draft returns a chat's draft (empty if it has none).
func (d *DB) Draft(ctx context.Context, convID string) (Draft, error) {
	var out Draft
	err := d.r.QueryRowContext(ctx, `SELECT draft_text, draft_reply_to FROM conv_local WHERE conv_id = ?`, convID).Scan(&out.Text, &out.ReplyToID)
	if err != nil && err != sql.ErrNoRows {
		return out, err
	}
	out.Files, err = d.ids(ctx, `SELECT path FROM draft_attachments WHERE conv_id = ? ORDER BY idx`, convID)
	return out, err
}

// SetDraft stores a chat's draft text and the message it replies to.
func (d *DB) SetDraft(ctx context.Context, convID, text, replyToID string) error {
	_, err := d.w.ExecContext(ctx, `INSERT INTO conv_local (conv_id, draft_text, draft_reply_to) VALUES (?, ?, ?)
ON CONFLICT(conv_id) DO UPDATE SET draft_text = excluded.draft_text, draft_reply_to = excluded.draft_reply_to`, convID, text, replyToID)
	return err
}

// SetDraftFiles replaces a chat's draft attachments.
func (d *DB) SetDraftFiles(ctx context.Context, convID string, paths []string) error {
	return d.tx(ctx, func(t *sql.Tx) error {
		if _, err := t.ExecContext(ctx, `DELETE FROM draft_attachments WHERE conv_id = ?`, convID); err != nil {
			return err
		}
		for i, p := range paths {
			if _, err := t.ExecContext(ctx, `INSERT INTO draft_attachments (conv_id, idx, path) VALUES (?, ?, ?)`, convID, i, p); err != nil {
				return err
			}
		}
		return nil
	})
}
