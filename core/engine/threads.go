package engine

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"sync/atomic"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

const (
	windowDefault = 100
	windowMax     = 200
	latestCount   = 50 // messages fetched when a chat is opened
	olderCount    = 50 // messages fetched per page when scrolling up
	// maxGapPages bounds how far a fetch of a chat's newest messages keeps
	// going to meet what is already stored.
	maxGapPages = 6
)

// ---- storing ----

// storeMessages stores messages and tells the app which chats changed. Only
// messages that differ from the stored copy count as changes.
func (e *Engine) storeMessages(d *db.DB, msgs ...*gm.Message) error {
	if len(msgs) == 0 {
		return nil
	}
	e.writeMu.Lock()
	rev := e.q.MarkDirty()
	changed, added, err := d.StoreMessages(e.ctx, rev, msgs...)
	if err == nil {
		e.mu.Lock()
		e.committed = rev
		e.mu.Unlock()
	}
	e.writeMu.Unlock()
	if err != nil {
		return err
	}
	// Is one of them the phone's copy of a message sent from here?
	scopes := e.matchEchoes(d, msgs, added)
	for _, m := range changed {
		if s := "thread:" + m.ConversationID; !slices.Contains(scopes, s) {
			scopes = append(scopes, s)
		}
	}
	if len(scopes) > 0 {
		e.q.MarkDirty(scopes...)
	}
	return nil
}

func (e *Engine) committedRev() int64 {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.committed
}

// mediaLabel is how a message with no text is summarised in a chat row or a
// notification.
func mediaLabel(media []gm.Media) string {
	if len(media) == 0 {
		return ""
	}
	all := func(prefix string) bool {
		for _, a := range media {
			if !strings.HasPrefix(a.MimeType, prefix) {
				return false
			}
		}
		return true
	}
	one := len(media) == 1
	switch {
	case all("image/"):
		if one {
			return "Photo"
		}
		return fmt.Sprintf("%d Photos", len(media))
	case all("video/"):
		if one {
			return "Video"
		}
		return fmt.Sprintf("%d Videos", len(media))
	case all("audio/"):
		if one {
			return "Audio message"
		}
		return fmt.Sprintf("%d Audio messages", len(media))
	}
	return "Attachment"
}

// shown reports whether a chat is on screen right now.
func (e *Engine) shown(convID string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.presence.Foreground && e.presence.VisibleConvID == convID
}

// onMessage handles a pushed message: new, or a change to one (status,
// reaction, the full picture arriving).
func (e *Engine) onMessage(m *gm.Message, live bool) {
	d, err := e.opened()
	if err != nil || m == nil || m.ID == "" {
		return
	}
	if err := e.storeMessages(d, m); err != nil {
		e.log.Warn().Err(err).Msg("storing a pushed message failed")
		return
	}
	defer e.maybeNotify(d, m, live)
	if !m.FromMe {
		e.mu.Lock()
		_, wasTyping := e.typing[m.ConversationID]
		delete(e.typing, m.ConversationID)
		e.mu.Unlock()
		if wasTyping {
			e.q.MarkDirty("chats")
		}
	}
	c, err := d.Conversation(e.ctx, m.ConversationID)
	if err != nil {
		return
	}
	if c == nil {
		// A chat this device has never seen; its own update usually follows,
		// but isn't relied on.
		e.goSafely(func() { e.learnChat(d, m.ConversationID) })
		return
	}
	if m.Status == gm.StatusTombstone || m.Timestamp.Before(c.LastMessageAt) {
		return
	}
	// The chat's row moves on without waiting for the phone's update.
	// Only a chat on screen counts as read: one left open in a closed or
	// backgrounded app waits, with no read receipt, until the user is back.
	open := e.shown(c.ID)
	preview := m.Text
	if preview == "" {
		if preview = mediaLabel(m.Media); preview == "" {
			preview = c.Preview
		}
	}
	// (An update to a message the chat already ends with, such as a
	// reaction or its full picture arriving, doesn't make the chat unread.)
	isNew := c.LastMessageID != m.ID
	unread := c.Unread || (isNew && !m.FromMe && !open)
	if isNew || c.Preview != preview || c.Unread != unread || !c.LastMessageAt.Equal(m.Timestamp) {
		_ = d.NewestMessage(e.ctx, c.ID, m.Timestamp, m.ID, preview, m.FromMe, unread)
	}
	if !m.FromMe {
		// A new message outdates a "mark read/unread" still on its way.
		if isNew {
			_ = d.ClearWantUnread(e.ctx, c.ID)
		}
		if open && !e.guest && (isNew || c.Unread) {
			e.goSafely(func() {
				ctx, cancel := e.req()
				defer cancel()
				_ = e.phone.MarkRead(ctx, c.ID, m.ID)
			})
		}
	}
	e.chatsChanged()
}

// learnChat asks the phone for a chat this device doesn't have.
func (e *Engine) learnChat(d *db.DB, convID string) {
	_ = e.once("chat:"+convID, func() error {
		ctx, cancel := e.req()
		defer cancel()
		asOf := e.tick()
		conv, err := e.phone.FetchConversation(ctx, convID)
		if err != nil || conv == nil {
			return err
		}
		return e.storeChats(d, asOf, []*gm.Conversation{conv})
	})
}

// ---- fetching ----

// fetchLatest reads a chat's newest messages from the phone. With closeGap
// it keeps reading back until it meets a message already stored, so a chat
// that was away for a while has no hole between old and new.
func (e *Engine) fetchLatest(convID string, count int, closeGap bool) error {
	return e.once(fmt.Sprintf("latest:%s:%d", convID, count), func() error {
		d, err := e.opened()
		if err != nil {
			return err
		}
		had, err := d.HasMessages(e.ctx, convID)
		if err != nil {
			return err
		}
		var cursor *gm.Cursor
		for pages := 0; pages < maxGapPages; pages++ {
			ctx, cancel := e.req()
			page, err := e.phone.FetchMessages(ctx, convID, count, cursor)
			cancel()
			if err != nil {
				return err
			}
			met, err := d.AnyKnown(e.ctx, page.Messages)
			if err != nil {
				return err
			}
			if err := e.storeMessages(d, page.Messages...); err != nil {
				return err
			}
			// A message found by asking is as new as one that was pushed.
			for _, m := range page.Messages {
				e.maybeNotify(d, m, false)
			}
			if page.Next == nil {
				// The page ends at the chat's first message. (An empty answer
				// proves nothing: the phone sometimes sends one by mistake.)
				if len(page.Messages) > 0 {
					e.mu.Lock()
					e.startReached[convID] = true
					e.mu.Unlock()
				}
				return nil
			}
			if !closeGap || !had || met || len(page.Messages) == 0 {
				return nil
			}
			cursor = page.Next
		}
		return nil
	})
}

// chatShown runs when a chat comes on screen: bring it up to date, then
// mark it read.
func (e *Engine) chatShown(convID string) {
	e.dismiss(convID) // it is being looked at
	if !e.phone.HasSession() {
		return
	}
	// A computer that isn't the active device shows what it has; taking the
	// phone's attention is left to the rules (policy.go). A phone on screen
	// takes it.
	e.mu.Lock()
	inactive := e.conn == api.ConnInactive
	e.mu.Unlock()
	if inactive && (e.desktop || !e.ensureActive(e.ctx, slotWait)) {
		return
	}
	if !e.connected() {
		return
	}
	if err := e.fetchLatest(convID, latestCount, true); err != nil {
		e.log.Warn().Err(err).Str("chat", convID).Msg("fetching an opened chat failed")
		return
	}
	e.markReadIfShown(convID)
}

// markReadIfShown marks a chat read on the phone (which sends the read
// receipt) if it is unread and on screen at this moment.
func (e *Engine) markReadIfShown(convID string) {
	d, err := e.opened()
	if err != nil || e.guest || !e.shown(convID) {
		return
	}
	c, err := d.Chat(e.ctx, convID)
	if err != nil || c == nil || !c.Unread {
		return
	}
	last := c.LastMessageID
	if rows, err := d.Messages(e.ctx, convID, 0, "", 1); err == nil && len(rows) > 0 {
		last = rows[0].ID
	}
	if last == "" {
		return
	}
	_ = d.ClearWantUnread(e.ctx, convID)
	_ = d.SetUnread(e.ctx, convID, false)
	e.chatsChanged()
	ctx, cancel := e.req()
	defer cancel()
	if err := e.phone.MarkRead(ctx, convID, last); err != nil {
		e.log.Warn().Err(err).Str("chat", convID).Msg("marking a chat read failed")
	}
}

func (e *Engine) loadOlder(ctx context.Context, p api.ConvParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	done, err := d.HistoryDone(ctx, p.ConvID)
	if err != nil {
		return api.None{}, err
	}
	e.mu.Lock()
	skip := done || e.startReached[p.ConvID] || e.loadingOlder[p.ConvID] || e.conn != api.ConnConnected
	if !skip {
		e.loadingOlder[p.ConvID] = true
	}
	e.mu.Unlock()
	if skip {
		return api.None{}, nil // everything is here already, or is on its way
	}
	e.q.MarkDirty("thread:" + p.ConvID)
	e.goSafely(func() {
		defer func() {
			e.mu.Lock()
			delete(e.loadingOlder, p.ConvID)
			e.mu.Unlock()
			e.q.MarkDirty("thread:" + p.ConvID)
		}()
		var cursor *gm.Cursor
		if oldest, err := d.OldestMessage(e.ctx, p.ConvID); err != nil {
			return
		} else if oldest != nil {
			cursor = &gm.Cursor{LastItemID: oldest.ID, LastItemTimestamp: oldest.Timestamp.UnixMicro()}
		}
		rctx, cancel := e.req()
		page, err := e.phone.FetchMessages(rctx, p.ConvID, olderCount, cursor)
		cancel()
		if err != nil {
			e.log.Warn().Err(err).Str("chat", p.ConvID).Msg("fetching older messages failed")
			return
		}
		if err := e.storeMessages(d, page.Messages...); err != nil {
			return
		}
		if page.Next == nil {
			e.mu.Lock()
			e.startReached[p.ConvID] = true
			e.mu.Unlock()
		}
	})
	return api.None{}, nil
}

// ---- reading ----

// chatInfo is what turning stored messages into bubbles needs to know about
// their chat.
type chatInfo struct {
	rcs   bool
	me    map[string]bool
	myID  string // the id my own messages and reactions carry
	names map[string]string
	files map[string]map[int]string // files on this device that attachments were sent from
	dir   string                    // the data folder (downloaded attachments are under it)
}

func (e *Engine) chatInfo(ctx context.Context, d *db.DB, convID string) (chatInfo, error) {
	info := chatInfo{me: map[string]bool{}, names: map[string]string{}, dir: e.dir}
	c, err := d.Conversation(ctx, convID)
	if err != nil || c == nil {
		return info, err
	}
	info.rcs, info.myID = c.IsRCS, c.OutgoingID
	if info.files, err = d.LocalFiles(ctx, convID); err != nil {
		return info, err
	}
	for _, p := range c.Participants {
		if p.IsMe {
			info.me[p.ID] = true
			info.myID = p.ID
		}
		if name := p.FullName; name != "" {
			info.names[p.ID] = name
		} else {
			info.names[p.ID] = p.Name
		}
	}
	return info, nil
}

func toMessage(r *db.Row, info chatInfo) api.Message {
	status := api.MessageStatus(r.Status)
	transport := api.Transport(r.Transport)
	out := api.Message{
		ID: r.ID, ConvID: r.ConversationID, Key: r.ID, SenderID: r.SenderID, SenderName: r.SenderName, FromMe: r.FromMe,
		At: r.Timestamp, Text: r.Text, Subject: r.Subject, ReplyToID: r.ReplyToID, Status: status, Transport: transport,
		E2EE: r.E2EE, Rev: r.Rev, Attachments: make([]api.Attachment, 0, len(r.Media)), Reactions: make([]api.Reaction, 0, len(r.Reactions)),
	}
	if r.TmpID != "" {
		out.Key = r.TmpID // the bubble keeps its identity from "waiting here" to "the phone has it"
	}
	if out.SenderName == "" {
		out.SenderName = info.names[r.SenderID]
	}
	for i, a := range r.Media {
		att := api.Attachment{
			Index: i, Name: a.Name, MimeType: a.MimeType, Size: a.Size, Width: a.Width, Height: a.Height,
			HasFull: a.ID != "" && len(a.Key) > 0, HasThumbnail: a.ThumbnailID != "",
		}
		// A file sent from here keeps showing the file it was sent from;
		// one downloaded earlier is shown from where it was saved.
		if path := info.files[r.ID][i]; path != "" && exists(path) {
			att.LocalPath = path
		} else if att.HasFull && info.dir != "" {
			if path := mediaPath(info.dir, a.ID, a.MimeType); exists(path) {
				att.LocalPath = path
			}
		}
		out.Attachments = append(out.Attachments, att)
	}
	for _, re := range r.Reactions {
		ids := re.ParticipantIDs
		if ids == nil {
			ids = []string{}
		}
		out.Reactions = append(out.Reactions, api.Reaction{
			Emoji: re.Emoji, ParticipantIDs: ids, Mine: slices.ContainsFunc(ids, func(id string) bool { return info.me[id] }),
		})
	}
	// Replies exist only on RCS: the phone drops the reply for SMS and MMS,
	// also for an SMS inside an RCS chat.
	out.CanReply = info.rcs && transport != api.TransportSMS && transport != api.TransportMMS &&
		status != api.StatusDeleted && status != api.StatusTombstone && status != api.StatusSending
	return out
}

func toMessages(rows []db.Row, info chatInfo) []api.Message {
	out := make([]api.Message, 0, len(rows))
	for i := range rows {
		out = append(out, toMessage(&rows[i], info))
	}
	return out
}

// anchor finds the message a window is asked relative to.
func anchor(ctx context.Context, d *db.DB, convID, id string) (*db.Row, error) {
	m, err := d.Message(ctx, id)
	if err != nil {
		return nil, err
	}
	if m == nil || (convID != "" && m.ConversationID != convID) {
		return nil, api.Errorf(api.ErrNotFound, "That message is no longer here.")
	}
	return m, nil
}

func (e *Engine) threadWindow(ctx context.Context, p api.ThreadWindowParams) (api.ThreadWindow, error) {
	d, err := e.opened()
	if err != nil {
		return api.ThreadWindow{}, err
	}
	limit := p.Limit
	if limit <= 0 {
		limit = windowDefault
	}
	limit = min(limit, windowMax)
	// Read before the rows: a change that lands in between is then reported
	// again by threadChanges, never missed.
	out := api.ThreadWindow{ConvID: p.ConvID, Rev: e.committedRev(), Pending: []api.Message{}, Scheduled: []api.Message{}}

	var rows []db.Row // newest first
	switch {
	case p.Around != "":
		m, err := anchor(ctx, d, p.ConvID, p.Around)
		if err != nil {
			return out, err
		}
		out.ConvID = m.ConversationID
		ts := db.Micros(m.Timestamp)
		older, err := d.Messages(ctx, m.ConversationID, ts, m.ID, limit/4)
		if err != nil {
			return out, err
		}
		newer, err := d.MessagesAfter(ctx, m.ConversationID, ts, m.ID, limit-len(older)-1)
		if err != nil {
			return out, err
		}
		slices.Reverse(newer)
		rows = append(append(newer, *m), older...)
	case p.Before != "":
		m, err := anchor(ctx, d, p.ConvID, p.Before)
		if err != nil {
			return out, err
		}
		out.ConvID = m.ConversationID
		if rows, err = d.Messages(ctx, m.ConversationID, db.Micros(m.Timestamp), m.ID, limit); err != nil {
			return out, err
		}
		if len(rows) == 0 {
			rows = nil
			out.ReachedStart = e.atStart(ctx, d, m.ConversationID)
		}
	case p.After != "":
		m, err := anchor(ctx, d, p.ConvID, p.After)
		if err != nil {
			return out, err
		}
		out.ConvID = m.ConversationID
		if rows, err = d.MessagesAfter(ctx, m.ConversationID, db.Micros(m.Timestamp), m.ID, limit); err != nil {
			return out, err
		}
		slices.Reverse(rows)
		out.ReachedEnd = len(rows) == 0
	default:
		if rows, err = d.Messages(ctx, p.ConvID, 0, "", limit); err != nil {
			return out, err
		}
		out.ReachedEnd = true
		if len(rows) == 0 {
			out.ReachedStart = e.atStart(ctx, d, p.ConvID)
		}
	}
	if len(rows) > 0 {
		newest, oldest := &rows[0], &rows[len(rows)-1]
		if !out.ReachedEnd {
			has, err := d.HasNewer(ctx, out.ConvID, db.Micros(newest.Timestamp), newest.ID)
			if err != nil {
				return out, err
			}
			out.ReachedEnd = !has
		}
		has, err := d.HasOlder(ctx, out.ConvID, db.Micros(oldest.Timestamp), oldest.ID)
		if err != nil {
			return out, err
		}
		out.ReachedStart = !has && e.atStart(ctx, d, out.ConvID)
	}
	info, err := e.chatInfo(ctx, d, out.ConvID)
	if err != nil {
		return out, err
	}
	out.Messages = toMessages(rows, info)
	if out.Pending, out.Scheduled, err = e.waiting(ctx, d, out.ConvID, info.myID); err != nil {
		return out, err
	}
	e.mu.Lock()
	out.LoadingOlder = e.loadingOlder[out.ConvID]
	e.mu.Unlock()
	return out, nil
}

// atStart reports whether the oldest message stored for a chat is known to
// be its first.
func (e *Engine) atStart(ctx context.Context, d *db.DB, convID string) bool {
	e.mu.Lock()
	reached := e.startReached[convID]
	e.mu.Unlock()
	if reached {
		return true
	}
	done, _ := d.HistoryDone(ctx, convID)
	return done
}

func (e *Engine) threadChanges(ctx context.Context, p api.ThreadChangesParams) (api.ThreadChanges, error) {
	d, err := e.opened()
	if err != nil {
		return api.ThreadChanges{}, err
	}
	out := api.ThreadChanges{ConvID: p.ConvID, Rev: e.committedRev(), Pending: []api.Message{}, Scheduled: []api.Message{}}
	var minTs int64
	if p.OldestID != "" {
		if m, err := d.Message(ctx, p.OldestID); err != nil {
			return out, err
		} else if m != nil {
			minTs = db.Micros(m.Timestamp)
		}
	}
	rows, err := d.MessagesChangedSince(ctx, p.ConvID, p.SinceRev, minTs)
	if err != nil {
		return out, err
	}
	if p.NewestID != "" {
		if m, err := d.Message(ctx, p.NewestID); err != nil {
			return out, err
		} else if m != nil {
			rows = slices.DeleteFunc(rows, func(r db.Row) bool {
				return r.Timestamp.After(m.Timestamp) || (r.Timestamp.Equal(m.Timestamp) && r.ID > m.ID)
			})
		}
	}
	info, err := e.chatInfo(ctx, d, p.ConvID)
	if err != nil {
		return out, err
	}
	out.Changed = toMessages(rows, info)
	out.Pending, out.Scheduled, err = e.waiting(ctx, d, p.ConvID, info.myID)
	return out, err
}

// ---- catching up ----

const (
	// behindChats is how many unread chats a catch-up fetches, behindCount
	// how many messages of each.
	behindChats = 8
	behindCount = 10
	// throttlePoll is how often the phone is asked while it has said it is
	// holding pushes back; throttleMax how long that is believed without
	// hearing that it stopped.
	throttlePoll = 15 * time.Second
	throttleMax  = 10 * time.Minute
)

// notifyMark is the time of the newest received message already handled:
// what arrived after it hasn't been seen by this device.
func (e *Engine) notifyMark(d *db.DB) time.Time {
	e.mu.Lock()
	mark := e.mark
	e.mu.Unlock()
	if !mark.IsZero() {
		return mark
	}
	raw, ok, _ := d.KV(e.ctx, "notify_mark")
	var us int64
	if ok {
		fmt.Sscan(raw, &us)
	}
	if us == 0 {
		us = time.Now().UnixMicro()
		_ = d.SetKV(e.ctx, "notify_mark", fmt.Sprint(us))
	}
	mark = time.UnixMicro(us)
	e.mu.Lock()
	e.mark = mark
	e.mu.Unlock()
	return mark
}

// catchUp fetches what arrived while this device wasn't listening: the
// chat list, then the newest messages of the chats something arrived in.
func (e *Engine) catchUp(ctx context.Context) error {
	return e.once("catchup", func() error {
		d, err := e.opened()
		if err != nil {
			return err
		}
		if !e.phone.HasSession() || !e.connected() {
			return api.Errorf(api.ErrNotConnected, "not connected")
		}
		mark := e.notifyMark(d)
		// What arrived is at the top of the list: the short list is enough
		// to go on and comes back sooner. The full one is asked for alongside.
		e.goSafely(func() {
			if err := e.refreshInbox(allChats); err != nil {
				e.log.Warn().Err(err).Msg("reading the chat list failed")
			}
		})
		if err := e.refreshInbox(recentChats); err != nil {
			return err
		}
		e.mu.Lock()
		open := e.presence.VisibleConvID
		e.mu.Unlock()
		behind, err := d.Behind(ctx, mark, behindChats+1)
		if err != nil {
			return err
		}
		// All at once: each is its own round trip to the phone.
		done := make(chan struct{}, len(behind)+1)
		var failed atomic.Int32
		n := 0
		for _, id := range behind {
			if id == open || n == behindChats {
				continue
			}
			n++
			e.goSafely(func() {
				defer func() { done <- struct{}{} }()
				if err := e.fetchLatest(id, behindCount, false); err != nil {
					failed.Add(1)
					e.log.Warn().Err(err).Str("chat", id).Msg("catch-up fetch failed")
				}
			})
		}
		if open != "" {
			n++
			e.goSafely(func() {
				defer func() { done <- struct{}{} }()
				if err := e.fetchLatest(open, latestCount, true); err == nil {
					e.markReadIfShown(open)
				} else {
					failed.Add(1)
					e.log.Warn().Err(err).Str("chat", open).Msg("catch-up fetch failed")
				}
			})
		}
		for ; n > 0; n-- {
			select {
			case <-done:
			case <-e.ctx.Done():
				return e.ctx.Err()
			}
		}
		if f := failed.Load(); f > 0 {
			return partialCatchUp{failed: int(f)}
		}
		return nil
	})
}

// partialCatchUp: the chat list was read, but some chats with something new
// couldn't be fetched, so what they hold hasn't been seen or announced.
type partialCatchUp struct{ failed int }

func (p partialCatchUp) Error() string {
	return fmt.Sprintf("catching up: %d chats couldn't be fetched", p.failed)
}

// onThrottle: the phone said it is holding pushes back (or has stopped).
// While it is, asking is the only way to see new messages promptly.
func (e *Engine) onThrottle(on bool) {
	e.mu.Lock()
	was := e.throttled
	e.throttled = on
	e.mu.Unlock()
	if !on || was {
		return
	}
	e.goSafely(func() {
		until := time.Now().Add(throttleMax)
		for {
			select {
			case <-e.ctx.Done():
				return
			case <-time.After(throttlePoll):
			}
			e.mu.Lock()
			still := e.throttled
			if still && !time.Now().Before(until) {
				still, e.throttled = false, false
			}
			open := e.presence.VisibleConvID
			e.mu.Unlock()
			if !still {
				return
			}
			if !e.connected() {
				continue
			}
			_ = e.refreshInbox(recentChats)
			if open != "" {
				if err := e.fetchLatest(open, latestCount, false); err == nil {
					e.markReadIfShown(open)
				}
			}
		}
	})
}
