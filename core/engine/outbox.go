package engine

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

// Every message on its way out is a row in the outbox table from the moment
// the user sends it, so nothing that happens afterwards (a crash, a kill, a
// lost connection, a restart) can lose its bubble:
//
//	queued ──▶ sending ──▶ accepted ──▶ (the phone's copy arrives: row removed)
//	   │           │            │
//	   └───────────┴────────────┴──▶ failed  ("Not Delivered": Try Again / Delete)
//
// Two rules hold everywhere:
//
//   - A message is handed to the phone at most once. A row is taken for
//     sending with a single UPDATE that only succeeds while it is queued; a
//     row whose outcome is unknown (the app died while the request was out)
//     is never sent again by itself: the chat is read back, and if the
//     message isn't there it becomes Not Delivered for the user to decide.
//   - The phone's word settles it. "Sent" is only believed when the phone's
//     own copy of the message has been seen, pushed or fetched. The push
//     can be minutes late or never come, so after a send the engine asks.
const (
	// sendGrace is how long a message may wait to go out: an offline
	// message becomes Not Delivered after it, and a scheduled one that is
	// later than this is held for the user instead of being sent.
	sendGrace = 10 * time.Minute
	// confirmWithin is how long the phone has to show a message it accepted.
	confirmWithin = 10 * time.Minute
	outboxTick    = 30 * time.Second
	// unconfirmedAfter: a send this old with no confirmation is asked about
	// on every tick.
	unconfirmedAfter = 8 * time.Second
	followUpCount    = 20
	fileSendMax      = 5 * time.Minute
	// echoSkew allows for the phone's clock when an echo has to be matched
	// by content.
	echoSkew = 5 * time.Minute
)

// sendFollowUps is when to ask after the phone accepted a send, while it
// hasn't been confirmed.
var sendFollowUps = []time.Duration{2 * time.Second, 5 * time.Second, 10 * time.Second, 20 * time.Second}

const (
	errOtherDevice = "kMessage is active on another device, so that didn’t go through."
	errNoAnswer    = "The phone didn’t answer in time. Check that it’s online and try again."
	errOffline     = "Couldn’t reach your phone. Check that it’s online and try again."
	errInterrupted = "kMessage was closed while this was being sent, and the phone doesn’t have it."
	errUnconfirmed = "The phone accepted this message but never showed it as sent."
	errFileGone    = "The file is no longer available. Attach it again to resend."
)

// explain puts an error from the phone in plain words.
func (e *Engine) explain(err error) string {
	if errors.Is(err, context.DeadlineExceeded) || strings.Contains(err.Error(), "context deadline exceeded") {
		e.mu.Lock()
		inactive := e.conn == api.ConnInactive
		e.mu.Unlock()
		if inactive {
			return errOtherDevice
		}
		return errNoAnswer
	}
	return err.Error()
}

// watched is a send the phone accepted that hasn't been confirmed yet.
type watched struct {
	convID string
	since  time.Time
	asked  time.Time // last time the chat was read back for it
}

// ---- queueing ----

// enqueue stores outgoing messages for a chat, in order, and starts them on
// their way. fromDraft empties the chat's draft in the same step.
func (e *Engine) enqueue(ctx context.Context, convID string, fromDraft bool, rows []db.Out) error {
	d, _, err := e.known(ctx, convID)
	if err != nil {
		return err
	}
	now := time.Now()
	for i := range rows {
		rows[i].TmpID, rows[i].ConvID, rows[i].CreatedAt, rows[i].QueuedAt = gm.NewTmpID(), convID, now, now
	}
	clear := ""
	if fromDraft {
		clear = convID
	}
	if err := d.AddOutbox(ctx, clear, rows...); err != nil {
		return err
	}
	scopes := []string{"thread:" + convID}
	if fromDraft {
		scopes = append(scopes, "draft:"+convID, "chats")
	}
	e.q.MarkDirty(scopes...)
	e.pump()
	return nil
}

func (e *Engine) pump() {
	select {
	case e.outSignal <- struct{}{}:
	default:
	}
}

func (e *Engine) sendText(ctx context.Context, p api.SendTextParams) (api.None, error) {
	text := strings.TrimSpace(p.Text)
	if text == "" {
		return api.None{}, nil
	}
	return api.None{}, e.enqueue(ctx, p.ConvID, false, []db.Out{{Text: text}})
}

// sendDraft sends (or schedules) what is in a chat's composer: the files in
// order, then the text. A reply quotes with the first thing sent.
func (e *Engine) sendDraft(ctx context.Context, p api.SendDraftParams) (api.None, error) {
	d, _, err := e.known(ctx, p.ConvID)
	if err != nil {
		return api.None{}, err
	}
	draft, err := d.Draft(ctx, p.ConvID)
	if err != nil {
		return api.None{}, err
	}
	var rows []db.Out
	for _, path := range draft.Files {
		rows = append(rows, db.Out{FilePath: path, FileName: filepath.Base(path), MIME: gm.MIMEOf(path)})
	}
	if text := strings.TrimSpace(draft.Text); text != "" {
		rows = append(rows, db.Out{Text: text})
	}
	if len(rows) == 0 {
		return api.None{}, nil
	}
	rows[0].ReplyToID = draft.ReplyToID
	if p.SendAt != nil && p.SendAt.After(time.Now()) {
		for i := range rows {
			rows[i].SendAt = *p.SendAt
		}
	}
	return api.None{}, e.enqueue(ctx, p.ConvID, true, rows)
}

// ---- the loop ----

// outLoop moves the outbox along: on every change, when a scheduled message
// comes due, and on a slow tick while anything is waiting.
func (e *Engine) outLoop() {
	for {
		wait := e.outboxPass()
		var timer <-chan time.Time
		if wait > 0 {
			timer = time.After(wait)
		}
		select {
		case <-e.ctx.Done():
			return
		case <-e.outSignal:
		case <-timer:
		}
	}
}

// outboxPass does everything that is due and returns how long until it
// should run again (0: not until something changes).
func (e *Engine) outboxPass() time.Duration {
	d, err := e.opened()
	if err != nil {
		return 0
	}
	rows, err := d.OutboxAll(e.ctx)
	if err != nil {
		return outboxTick
	}
	now := time.Now()
	e.mu.Lock()
	conn, started := e.conn, e.started
	e.mu.Unlock()
	reachable := conn == api.ConnConnected || conn == api.ConnInactive

	next := time.Duration(0)
	sooner := func(d time.Duration) {
		if next == 0 || d < next {
			next = max(d, time.Millisecond)
		}
	}
	due := map[string]bool{}
	active := false // anything that needs the slow tick
	for i := range rows {
		o := &rows[i]
		switch {
		case o.Held:
		case o.Scheduled() && o.SendAt.After(now):
			sooner(o.SendAt.Sub(now))
		case o.Scheduled() && (o.SendAt.Before(started) || now.Sub(o.SendAt) > sendGrace):
			// Due long ago, or while kMessage wasn't running: never sent
			// by itself. It waits for Send Now or Discard.
			if ok, _ := d.HoldOut(e.ctx, o.ID); ok {
				e.q.MarkDirty("status", "thread:"+o.ConvID)
			}
		case o.Scheduled():
			due[o.ConvID], active = true, true
			sooner(o.SendAt.Add(sendGrace).Sub(now))
		case o.State == db.OutQueued && now.Sub(o.QueuedAt) > sendGrace:
			e.failOut(d, o, errOffline, db.OutQueued)
		case o.State == db.OutQueued:
			due[o.ConvID], active = true, true
			sooner(o.QueuedAt.Add(sendGrace).Sub(now))
		case o.State == db.OutAccepted && now.Sub(o.AcceptedAt) > confirmWithin:
			e.failOut(d, o, errUnconfirmed, db.OutAccepted)
			e.unwatch(o.TmpID)
		case o.State == db.OutAccepted:
			active = true
			e.watch(o.TmpID, o.ConvID, o.AcceptedAt)
		case o.State == db.OutSending:
			active = true
			if e.interrupted(o.ID) && reachable {
				e.goSafely(func() { e.reconcile(d, *o) })
			}
		}
	}
	if reachable {
		for convID := range due {
			e.startSender(convID)
		}
		if e.askAboutUnconfirmed(d, now) {
			sooner(outboxTick)
		}
	}
	if active {
		sooner(outboxTick)
	}
	return next
}

// failOut turns a message into "Not Delivered".
func (e *Engine) failOut(d *db.DB, o *db.Out, reason string, from ...string) {
	if ok, _ := d.FailOut(e.ctx, o.ID, reason, from...); ok {
		e.q.MarkDirty("thread:"+o.ConvID, "status")
	}
}

// ---- sending ----

// startSender runs a chat's sender unless it is running already. One sender
// per chat keeps a chat's messages in order; chats don't wait for each other.
func (e *Engine) startSender(convID string) {
	e.mu.Lock()
	state := e.senders[convID]
	if state == senderIdle {
		e.senders[convID] = senderRunning
	} else {
		// It may be about to finish: have it look once more.
		e.senders[convID] = senderAgain
	}
	e.mu.Unlock()
	if state != senderIdle {
		return
	}
	e.goSafely(func() {
		for {
			e.sendChat(convID)
			e.mu.Lock()
			again := e.senders[convID] == senderAgain
			if again {
				e.senders[convID] = senderRunning
			} else {
				delete(e.senders, convID)
			}
			e.mu.Unlock()
			if !again {
				return
			}
		}
	})
}

const (
	senderIdle = iota
	senderRunning
	senderAgain
)

func (e *Engine) sendChat(convID string) {
	d, err := e.opened()
	if err != nil {
		return
	}
	for e.ctx.Err() == nil {
		now := time.Now()
		o, err := d.NextDue(e.ctx, convID, now)
		if err != nil || o == nil {
			return
		}
		scheduled := !o.SendAt.IsZero()
		e.mu.Lock()
		conn, started := e.conn, e.started
		e.mu.Unlock()
		if scheduled && (o.SendAt.Before(started) || now.Sub(o.SendAt) > sendGrace) {
			return // overdue: the pass sets it aside
		}
		switch conn {
		case api.ConnConnected:
		case api.ConnInactive:
			// A send takes the phone's attention from whichever device has it.
			if !e.ensureActive(e.ctx, slotWait) {
				e.failOut(d, o, errOtherDevice, db.OutQueued)
				if !scheduled {
					e.fail(errOtherDevice)
				}
				continue
			}
		default:
			return // offline: it waits, up to sendGrace
		}
		if o.FilePath != "" {
			if _, err := os.Stat(o.FilePath); err != nil {
				e.failOut(d, o, errFileGone, db.OutQueued)
				continue
			}
		}
		if ok, err := d.ClaimOut(e.ctx, o.ID, now); err != nil || !ok {
			continue // discarded or taken meanwhile
		}
		e.q.MarkDirty("thread:" + convID)
		err = e.send(o)
		if e.ctx.Err() != nil {
			// Shutting down with the request out: whether it went is unknown.
			// The row stays "sending" and is looked into at the next start.
			return
		}
		if err == nil {
			accepted := time.Now()
			if ok, _ := d.OutAcceptedAt(e.ctx, o.ID, accepted); ok {
				e.watch(o.TmpID, convID, accepted)
				e.goSafely(func() { e.followUp(d, o.TmpID, convID) })
			}
			e.q.MarkDirty("thread:" + convID)
			continue
		}
		// The call failed. If the phone's copy arrived all the same (it
		// answered late), the row is gone and there is nothing to report.
		if ok, _ := d.FailOut(e.ctx, o.ID, e.explain(err), db.OutSending); ok {
			e.log.Warn().Err(err).Str("chat", convID).Msg("send failed")
			e.q.MarkDirty("thread:" + convID)
			if !scheduled {
				e.fail(e.explain(err))
			}
		}
	}
}

func (e *Engine) send(o *db.Out) error {
	opts := gm.SendOptions{TmpID: o.TmpID, ReplyToID: o.ReplyToID, MIME: o.MIME}
	if o.FilePath == "" {
		ctx, cancel := e.req()
		defer cancel()
		_, err := e.phone.SendText(ctx, o.ConvID, o.Text, opts)
		return err
	}
	ctx, cancel := context.WithTimeout(e.ctx, fileSendMax)
	defer cancel()
	_, err := e.phone.SendFile(ctx, o.ConvID, o.FilePath, o.Text, opts)
	return err
}

// ---- confirmation ----

// matchEchoes checks stored messages against the outbox: the phone's copy
// of a message sent from here confirms it. It returns the threads whose
// waiting list changed.
func (e *Engine) matchEchoes(d *db.DB, msgs, added []*gm.Message) (scopes []string) {
	// A watched message the phone reports as past "sending" is done.
	for _, m := range msgs {
		if m != nil && m.TmpID != "" && m.Status != gm.StatusSending {
			e.unwatch(m.TmpID)
		}
	}
	var byChat map[string][]db.Out
	for _, m := range msgs {
		if m == nil || !m.FromMe {
			continue
		}
		if byChat == nil {
			if n, err := d.OutboxCount(e.ctx); err != nil || n == 0 {
				return nil
			}
			byChat = map[string][]db.Out{}
		}
		rows, ok := byChat[m.ConversationID]
		if !ok {
			rows, _ = d.Outbox(e.ctx, m.ConversationID)
			byChat[m.ConversationID] = rows
		}
		i := -1
		if m.TmpID != "" {
			// A late echo also replaces a message that was given up on.
			i = slices.IndexFunc(rows, func(o db.Out) bool { return o.TmpID == m.TmpID })
		} else if slices.Contains(added, m) {
			// The phone didn't carry the id through: the oldest message of
			// the same kind that is on its way. Only for a message that is
			// new here, so an old "ok" fetched again can't confirm a new one.
			i = slices.IndexFunc(rows, func(o db.Out) bool {
				if o.State != db.OutSending && o.State != db.OutAccepted || m.Timestamp.Before(o.QueuedAt.Add(-echoSkew)) {
					return false
				}
				if len(m.Media) > 0 {
					return o.FilePath != ""
				}
				return o.FilePath == "" && o.Text == m.Text
			})
		}
		if i < 0 {
			continue
		}
		if err := d.ConfirmOut(e.ctx, &rows[i], m.ID); err != nil {
			continue
		}
		// It stays watched while the phone itself still says "sending".
		if m.Status != gm.StatusSending {
			e.unwatch(rows[i].TmpID)
		}
		byChat[m.ConversationID] = slices.Delete(rows, i, i+1)
		if s := "thread:" + m.ConversationID; !slices.Contains(scopes, s) {
			scopes = append(scopes, s)
		}
	}
	return scopes
}

func (e *Engine) watch(tmpID, convID string, since time.Time) {
	e.mu.Lock()
	if _, ok := e.watching[tmpID]; !ok {
		e.watching[tmpID] = &watched{convID: convID, since: since}
	}
	e.mu.Unlock()
}

func (e *Engine) unwatch(tmpID string) {
	e.mu.Lock()
	delete(e.watching, tmpID)
	e.mu.Unlock()
}

func (e *Engine) isWatched(tmpID string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.watching[tmpID] != nil
}

// followUp asks about a send a few times soon after the phone accepted it,
// instead of waiting for an update that may be late.
func (e *Engine) followUp(d *db.DB, tmpID, convID string) {
	waited := time.Duration(0)
	for _, at := range sendFollowUps {
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(at - waited):
		}
		waited = at
		if !e.isWatched(tmpID) {
			return
		}
		e.readBack(convID)
	}
}

// readBack fetches a chat's newest messages so a confirmation that wasn't
// pushed is seen.
func (e *Engine) readBack(convID string) {
	e.mu.Lock()
	for _, w := range e.watching {
		if w.convID == convID {
			w.asked = time.Now()
		}
	}
	e.mu.Unlock()
	if err := e.fetchLatest(convID, followUpCount, false); err != nil {
		e.log.Debug().Err(err).Str("chat", convID).Msg("reading back after a send failed")
	}
}

// askAboutUnconfirmed is the slower net under followUp: every chat with a
// send still unconfirmed is read back on each tick, for up to
// confirmWithin. It reports whether anything is still being watched.
func (e *Engine) askAboutUnconfirmed(d *db.DB, now time.Time) bool {
	var chats []string
	e.mu.Lock()
	for id, w := range e.watching {
		age := now.Sub(w.since)
		switch {
		case age > confirmWithin:
			delete(e.watching, id)
		case age >= unconfirmedAfter && now.Sub(w.asked) >= outboxTick && !slices.Contains(chats, w.convID):
			chats = append(chats, w.convID)
		}
	}
	any := len(e.watching) > 0
	e.mu.Unlock()
	for _, convID := range chats {
		e.goSafely(func() { e.readBack(convID) })
	}
	return any
}

// ---- after a crash ----

// interrupted reports whether a row was found "sending" when this run
// started: the request was out when the last run ended.
func (e *Engine) interrupted(id int64) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.leftSending[id]
}

// reconcile finds out what became of a message whose send was interrupted:
// the chat is read back, and its echo (if the phone has the message)
// confirms it like any other. If the phone doesn't have it, it is Not
// Delivered. It is never sent again by itself.
func (e *Engine) reconcile(d *db.DB, o db.Out) {
	_ = e.once("reconcile:"+o.TmpID, func() error {
		if err := e.fetchLatest(o.ConvID, followUpCount, false); err != nil {
			return err // asked again on the next pass
		}
		e.mu.Lock()
		delete(e.leftSending, o.ID)
		e.mu.Unlock()
		e.failOut(d, &o, errInterrupted, db.OutSending)
		e.pump()
		return nil
	})
}

// fileOf returns a file on this device holding an attachment's content, or
// "" if there is none.
func (e *Engine) fileOf(ctx context.Context, d *db.DB, m *db.Row, idx int) (string, error) {
	files, err := d.LocalFiles(ctx, m.ConversationID)
	if err != nil {
		return "", err
	}
	if path := files[m.ID][idx]; path != "" {
		if _, err := os.Stat(path); err == nil {
			return path, nil
		}
	}
	return "", nil
}

// ---- acting on messages the phone has ----

// react adds my reaction with this emoji, or removes it if it is already
// mine (a different one of mine is replaced). It shows at once and is put
// back if the phone refuses.
func (e *Engine) react(ctx context.Context, p api.ReactParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	m, err := d.Message(ctx, p.MessageID)
	if err != nil {
		return api.None{}, err
	}
	if m == nil {
		return api.None{}, api.Errorf(api.ErrNotFound, "That message is no longer here.")
	}
	info, err := e.chatInfo(ctx, d, m.ConversationID)
	if err != nil {
		return api.None{}, err
	}
	me := info.myID
	remove := false
	var next []gm.Reaction
	for _, r := range m.Reactions {
		if !slices.Contains(r.ParticipantIDs, me) {
			next = append(next, r)
			continue
		}
		if r.Emoji == p.Emoji {
			remove = true
		}
		if others := slices.DeleteFunc(slices.Clone(r.ParticipantIDs), func(id string) bool { return id == me }); len(others) > 0 {
			next = append(next, gm.Reaction{Emoji: r.Emoji, ParticipantIDs: others})
		}
	}
	if !remove {
		next = append(next, gm.Reaction{Emoji: p.Emoji, ParticipantIDs: []string{me}})
	}
	set := func(reactions []gm.Reaction) {
		e.writeMu.Lock()
		rev := e.q.MarkDirty()
		if d.SetReactions(e.ctx, m.ID, rev, reactions) == nil {
			e.mu.Lock()
			e.committed = rev
			e.mu.Unlock()
		}
		e.writeMu.Unlock()
		e.q.MarkDirty("thread:" + m.ConversationID)
	}
	set(next)
	e.goSafely(func() {
		rctx, cancel := e.req()
		defer cancel()
		if err := e.phone.React(rctx, m.ConversationID, m.ID, p.Emoji, remove); err != nil {
			set(m.Reactions) // put it back
			e.fail(e.explain(err))
		}
	})
	return api.None{}, nil
}

// deleteMessage deletes a message on the phone (for me only).
func (e *Engine) deleteMessage(ctx context.Context, p api.MessageParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	m, err := d.Message(ctx, p.MessageID)
	if err != nil {
		return api.None{}, err
	}
	if m == nil {
		return api.None{}, api.Errorf(api.ErrNotFound, "That message is no longer here.")
	}
	if err := e.phone.DeleteMessage(ctx, m.ID); err != nil {
		return api.None{}, api.Errorf(api.ErrRefused, "%s", e.explain(err))
	}
	e.writeMu.Lock()
	rev := e.q.MarkDirty()
	if err = d.MarkMessageDeleted(ctx, m.ID, rev); err == nil {
		e.mu.Lock()
		e.committed = rev
		e.mu.Unlock()
	}
	e.writeMu.Unlock()
	e.q.MarkDirty("thread:" + m.ConversationID)
	return api.None{}, err
}

// ---- the calls on waiting messages ----

// local finds an outgoing message by the id its bubble carries.
func (e *Engine) local(ctx context.Context, id string) (*db.DB, *db.Out, error) {
	d, err := e.opened()
	if err != nil {
		return nil, nil, err
	}
	o, err := d.OutByTmpID(ctx, id)
	return d, o, err
}

var errGone = api.Errorf(api.ErrNotFound, "That message is no longer waiting.")

// retrySend is Try Again on a message that wasn't delivered: it goes out as
// a new message, at the bottom of the chat.
func (e *Engine) retrySend(ctx context.Context, p api.MessageParams) (api.None, error) {
	d, o, err := e.local(ctx, p.MessageID)
	if err != nil {
		return api.None{}, err
	}
	if o == nil {
		return api.None{}, e.retryReported(ctx, d, p.MessageID)
	}
	if o.State != db.OutFailed {
		return api.None{}, errGone
	}
	if o.FilePath != "" {
		if _, err := os.Stat(o.FilePath); err != nil {
			return api.None{}, api.Errorf(api.ErrNotFound, errFileGone)
		}
	}
	if ok, err := d.DeleteOut(ctx, o.ID, db.OutFailed); err != nil || !ok {
		return api.None{}, err
	}
	return api.None{}, e.enqueue(ctx, o.ConvID, false, []db.Out{{
		Text: o.Text, FilePath: o.FilePath, FileName: o.FileName, MIME: o.MIME, ReplyToID: o.ReplyToID,
	}})
}

// retryReported is Try Again on a failure the phone itself reported (the
// message is on the phone, marked failed).
func (e *Engine) retryReported(ctx context.Context, d *db.DB, id string) error {
	m, err := d.Message(ctx, id)
	if err != nil {
		return err
	}
	if m == nil || !m.FromMe || m.Status != gm.StatusFailed {
		return errGone
	}
	if len(m.Media) > 0 {
		// The file has to come back from the phone first.
		path, err := e.fileOf(ctx, d, m, 0)
		if err != nil || path == "" {
			return api.Errorf(api.ErrNotFound, errFileGone)
		}
		return e.enqueue(ctx, m.ConversationID, false, []db.Out{{
			Text: m.Text, FilePath: path, FileName: m.Media[0].Name, MIME: m.Media[0].MimeType, ReplyToID: m.ReplyToID,
		}})
	}
	return e.enqueue(ctx, m.ConversationID, false, []db.Out{{Text: m.Text, ReplyToID: m.ReplyToID}})
}

// discardSend deletes a message that is waiting, scheduled or wasn't delivered.
func (e *Engine) discardSend(ctx context.Context, p api.MessageParams) (api.None, error) {
	d, o, err := e.local(ctx, p.MessageID)
	if err != nil {
		return api.None{}, err
	}
	if o == nil {
		// A failure the phone reported is a message on the phone.
		return e.deleteMessage(ctx, p)
	}
	ok, err := d.DeleteOut(ctx, o.ID, db.OutQueued, db.OutFailed)
	if err != nil {
		return api.None{}, err
	}
	if !ok {
		return api.None{}, api.Errorf(api.ErrInvalid, "That message is already on its way.")
	}
	e.q.MarkDirty("thread:"+o.ConvID, "status")
	e.pump()
	return api.None{}, nil
}

// sendNow sends a scheduled or held message now.
func (e *Engine) sendNow(ctx context.Context, p api.MessageParams) (api.None, error) {
	d, o, err := e.local(ctx, p.MessageID)
	if err != nil {
		return api.None{}, err
	}
	if o == nil || o.State != db.OutQueued {
		return api.None{}, errGone
	}
	if _, err := d.SendOutNow(ctx, o.ID, time.Now()); err != nil {
		return api.None{}, err
	}
	e.q.MarkDirty("thread:"+o.ConvID, "status")
	e.pump()
	return api.None{}, nil
}

// editScheduled cancels a scheduled message and puts it back in the composer.
func (e *Engine) editScheduled(ctx context.Context, p api.MessageParams) (api.Draft, error) {
	d, o, err := e.local(ctx, p.MessageID)
	if err != nil {
		return api.Draft{}, err
	}
	if o == nil || o.State != db.OutQueued {
		return api.Draft{}, errGone
	}
	if ok, err := d.DeleteOut(ctx, o.ID, db.OutQueued); err != nil || !ok {
		return api.Draft{}, errGone
	}
	draft, err := d.Draft(ctx, o.ConvID)
	if err != nil {
		return api.Draft{}, err
	}
	if o.FilePath != "" {
		draft.Files = append(draft.Files, o.FilePath)
		err = d.SetDraftFiles(ctx, o.ConvID, draft.Files)
	} else {
		draft.Text = o.Text
		err = d.SetDraft(ctx, o.ConvID, o.Text, o.ReplyToID)
	}
	if err != nil {
		return api.Draft{}, err
	}
	e.q.MarkDirty("thread:"+o.ConvID, "draft:"+o.ConvID, "chats", "status")
	e.pump()
	return e.draft(ctx, api.ConvParams{ConvID: o.ConvID})
}

// ---- drafts (text and reply target; attachments are handled with files) ----

func (e *Engine) draft(ctx context.Context, p api.ConvParams) (api.Draft, error) {
	d, err := e.opened()
	if err != nil {
		return api.Draft{}, err
	}
	dr, err := d.Draft(ctx, p.ConvID)
	out := api.Draft{ConvID: p.ConvID, Text: dr.Text, ReplyToID: dr.ReplyToID, Attachments: dr.Files}
	if out.Attachments == nil {
		out.Attachments = []string{}
	}
	return out, err
}

func (e *Engine) setDraft(ctx context.Context, p api.SetDraftParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	was, err := d.Draft(ctx, p.ConvID)
	if err != nil || (was.Text == p.Text && was.ReplyToID == p.ReplyToID) {
		return api.None{}, err
	}
	if err := d.SetDraft(ctx, p.ConvID, p.Text, p.ReplyToID); err != nil {
		return api.None{}, err
	}
	e.q.MarkDirty("draft:"+p.ConvID, "chats")
	return api.None{}, nil
}

// ---- how waiting messages look ----

func localMessage(o *db.Out, me string) api.Message {
	m := api.Message{
		ID: o.TmpID, ConvID: o.ConvID, Key: o.TmpID, SenderID: me, FromMe: true, At: o.CreatedAt, Text: o.Text,
		ReplyToID: o.ReplyToID, Local: true, Error: o.Error, Transport: api.TransportUnknown,
		Attachments: []api.Attachment{}, Reactions: []api.Reaction{},
	}
	switch {
	case o.State == db.OutFailed:
		m.Status = api.StatusFailed
	case o.Held:
		m.Status = api.StatusHeld
	case o.Scheduled():
		m.Status = api.StatusScheduled
	case o.State == db.OutQueued:
		m.Status = api.StatusQueued
	default:
		m.Status = api.StatusSending
	}
	if !o.SendAt.IsZero() {
		at := o.SendAt
		m.SendAt = &at
	}
	if o.FilePath != "" {
		a := api.Attachment{Name: o.FileName, MimeType: o.MIME, LocalPath: o.FilePath, HasFull: true}
		if st, err := os.Stat(o.FilePath); err == nil {
			a.Size = st.Size()
		}
		m.Attachments = append(m.Attachments, a)
	}
	return m
}

// waiting returns a chat's outgoing messages as bubbles: those on their way
// or not delivered (oldest first), and those scheduled (soonest first).
func (e *Engine) waiting(ctx context.Context, d *db.DB, convID, me string) (pending, scheduled []api.Message, err error) {
	pending, scheduled = []api.Message{}, []api.Message{}
	rows, err := d.Outbox(ctx, convID)
	if err != nil {
		return
	}
	for i := range rows {
		switch o := &rows[i]; {
		case o.Held: // shown for review, not in the chat
		case o.Scheduled():
			scheduled = append(scheduled, localMessage(o, me))
		default:
			pending = append(pending, localMessage(o, me))
		}
	}
	slices.SortStableFunc(scheduled, func(a, b api.Message) int { return a.SendAt.Compare(*b.SendAt) })
	return
}

// held returns the scheduled messages set aside for the user to decide about.
func (e *Engine) held(ctx context.Context, d *db.DB) []api.Message {
	out := []api.Message{}
	rows, err := d.OutboxAll(ctx)
	if err != nil {
		return out
	}
	for i := range rows {
		if rows[i].Held {
			out = append(out, localMessage(&rows[i], ""))
		}
	}
	return out
}
