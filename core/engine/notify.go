package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"strings"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

// Which messages get a notification.
//
// The engine keeps a mark: the time of the newest received message it has
// already dealt with, stored so it survives a restart. A message newer than
// the mark is new, however it got here: pushed live, replayed by the phone
// after a reconnect, or found by asking. It is announced once, and the mark
// moves on. The app only shows what it is told to (an Effect of type
// notify) and takes down what it is told to (dismiss).
const (
	// replayWindow is how long messages that didn't arrive live are gathered
	// before they are announced, so a burst (after a reconnect, or after
	// taking the phone's attention back) goes out in the order it was sent
	// even when it arrives newest first.
	replayWindow = 400 * time.Millisecond
	// staleUpdate: a live update to a message older than this that isn't
	// newer than the mark is not a new message (the full-size picture of an
	// old one arriving, say).
	staleUpdate = 2 * time.Minute
)

// ---- settings ----

func defaultSettings() api.EngineSettings {
	return api.EngineSettings{
		Notifications: true, NotificationPreview: true, NotificationSound: true, SendTypingIndicators: true,
		DownloadHistory: true, CheckForUpdates: true,
	}
}

func loadSettings(ctx context.Context, d *db.DB) api.EngineSettings {
	s := defaultSettings()
	if raw, ok, _ := d.KV(ctx, "settings"); ok {
		_ = json.Unmarshal([]byte(raw), &s)
	}
	return s
}

func (e *Engine) getSettings(context.Context, api.None) (api.EngineSettings, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.settings, nil
}

func (e *Engine) setSettings(ctx context.Context, s api.EngineSettings) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	raw, _ := json.Marshal(s)
	if err := d.SetKV(ctx, "settings", string(raw)); err != nil {
		return api.None{}, err
	}
	e.mu.Lock()
	was := e.settings
	e.settings = s
	e.mu.Unlock()
	e.q.MarkDirty("settings")
	if was.DownloadHistory != s.DownloadHistory {
		if s.DownloadHistory {
			e.maybeStartHistory()
		} else {
			e.stopHistory()
		}
		e.q.MarkDirty("progress", "status")
	}
	return api.None{}, nil
}

func (e *Engine) uiPrefs(ctx context.Context, _ api.None) (api.UIPrefs, error) {
	d, err := e.opened()
	if err != nil {
		return api.UIPrefs{}, err
	}
	raw, ok, err := d.KV(ctx, "ui_prefs")
	if !ok {
		raw = "{}"
	}
	return api.UIPrefs{JSON: raw}, err
}

func (e *Engine) setUIPrefs(ctx context.Context, p api.UIPrefs) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	if !json.Valid([]byte(p.JSON)) {
		return api.None{}, api.Errorf(api.ErrInvalid, "the preferences aren't valid JSON")
	}
	if err := d.SetKV(ctx, "ui_prefs", p.JSON); err != nil {
		return api.None{}, err
	}
	e.q.MarkDirty("settings")
	return api.None{}, nil
}

// setTyping shows or hides my typing indicator for the other side. Not
// when it is off here, or off on the phone (which then doesn't show theirs
// either).
func (e *Engine) setTyping(_ context.Context, p api.TypingParams) (api.None, error) {
	e.mu.Lock()
	off := !e.settings.SendTypingIndicators || (e.phoneRCS != nil && !e.phoneRCS.ShowTypingIndicators)
	guest := e.guest
	e.mu.Unlock()
	if guest || (p.Typing && off) || !e.connected() {
		return api.None{}, nil
	}
	e.goSafely(func() {
		ctx, cancel := e.req()
		defer cancel()
		_ = e.phone.SetTyping(ctx, p.ConvID, p.Typing)
	})
	return api.None{}, nil
}

// ---- the mark ----

func (e *Engine) setMark(d *db.DB, t time.Time) {
	e.mu.Lock()
	e.mark = t
	e.mu.Unlock()
	_ = d.SetKV(e.ctx, "notify_mark", fmt.Sprint(t.UnixMicro()))
}

// ---- deciding ----

// maybeNotify considers a stored message for a notification. live says it
// was pushed as it happened; anything else (a replay, or found by asking)
// is gathered first.
func (e *Engine) maybeNotify(d *db.DB, m *gm.Message, live bool) {
	if m == nil || m.FromMe || m.Status != gm.StatusReceived {
		return
	}
	mark := e.notifyMark(d)
	if !live {
		if !m.Timestamp.After(mark) {
			return
		}
		e.mu.Lock()
		e.replayed = append(e.replayed, m)
		first := e.replayFlush == nil
		if first {
			e.replayFlush = make(chan struct{})
		}
		e.mu.Unlock()
		if first {
			e.goSafely(func() {
				select {
				case <-e.ctx.Done():
				case <-time.After(replayWindow):
					e.flushReplayed(d)
				}
			})
		}
		return
	}
	unseen := m.Timestamp.After(mark)
	if unseen {
		e.setMark(d, m.Timestamp)
	}
	// Not new: a live update to an older message. (One that just arrived
	// and lost a race with an even newer one still notifies.)
	if !unseen && time.Since(m.Timestamp) > staleUpdate {
		return
	}
	e.notifyFor(d, m)
}

// flushReplayed announces the gathered messages, oldest first. Each is
// judged against the mark as it was before the burst.
func (e *Engine) flushReplayed(d *db.DB) {
	mark := e.notifyMark(d)
	e.mu.Lock()
	batch := e.replayed
	done := e.replayFlush
	e.replayed, e.replayFlush = nil, nil
	e.mu.Unlock()
	slices.SortStableFunc(batch, func(a, b *gm.Message) int { return a.Timestamp.Compare(b.Timestamp) })
	newest := mark
	for _, m := range batch {
		if !m.Timestamp.After(mark) {
			continue
		}
		if m.Timestamp.After(newest) {
			newest = m.Timestamp
		}
		e.notifyFor(d, m)
	}
	if newest.After(mark) {
		e.setMark(d, newest)
	}
	if done != nil {
		close(done)
	}
}

// settleNotifications waits until messages gathered so far have been
// announced (so "every notification for this wake-up" is a known number).
func (e *Engine) settleNotifications(ctx context.Context) {
	e.mu.Lock()
	done := e.replayFlush
	e.mu.Unlock()
	if done == nil {
		return
	}
	select {
	case <-done:
	case <-ctx.Done():
	}
}

func (e *Engine) notifyFor(d *db.DB, m *gm.Message) {
	e.mu.Lock()
	s := e.settings
	already := e.notified[m.ID]
	e.notified[m.ID] = true
	e.mu.Unlock()
	if already || !s.Notifications {
		return // once per message
	}
	c, _ := d.Chat(e.ctx, m.ConversationID)
	if c != nil && (c.Muted || c.Blocked) {
		return
	}
	if e.shown(m.ConversationID) && !s.NotifyWhenFocused {
		return
	}
	n := api.Notice{ConvID: m.ConversationID, MessageID: m.ID, Sender: m.SenderName, At: m.Timestamp, Sound: s.NotificationSound, Body: "New message"}
	if c != nil {
		n.IsGroup = c.IsGroup
		if n.Sender == "" {
			for _, p := range c.Participants {
				if p.ID == m.SenderID {
					if n.Sender = p.FullName; n.Sender == "" {
						n.Sender = p.Name
					}
				}
			}
		}
		n.ChatName = c.Name
	}
	if n.ChatName == "" {
		if n.ChatName = n.Sender; n.ChatName == "" {
			n.ChatName = "New message"
		}
	}
	if s.NotificationPreview {
		if text := strings.TrimSpace(m.Text); text != "" {
			n.Body = text
		} else if label := mediaLabel(m.Media); label != "" {
			n.Body = label
		}
	}
	e.mu.Lock()
	if last := e.notifiedAt[m.ConversationID]; m.Timestamp.After(last) {
		e.notifiedAt[m.ConversationID] = m.Timestamp
	}
	e.mu.Unlock()
	e.q.Effect(api.Effect{Type: api.EffectNotify, Notify: &n})
}

// ---- taking notifications down ----

// dismiss takes a chat's notification down.
func (e *Engine) dismiss(convID string) {
	e.mu.Lock()
	delete(e.notifiedAt, convID)
	e.mu.Unlock()
	e.q.Effect(api.Effect{Type: api.EffectDismiss, ConvID: convID})
}

// dismissIfRead: the phone reports a chat as read (here, on the phone, on
// another device), so its notification goes; unless a newer message was
// announced since, which that report doesn't cover.
func (e *Engine) dismissIfRead(c *gm.Conversation, wasUnread bool) {
	if c.Unread {
		return
	}
	e.mu.Lock()
	last, announced := e.notifiedAt[c.ID]
	e.mu.Unlock()
	// Announced this run: only a report that covers that message counts.
	// Otherwise (a notification left by an earlier run): unread became read.
	if (announced && !c.LastMessageAt.Before(last)) || (!announced && wasUnread) {
		e.dismiss(c.ID)
	}
}

// ---- actions on a notification ----

// freshen makes sure the connection is worth using before a notification
// action on a phone: a backgrounded app's connection is often dead without
// knowing it. It reports whether the phone can be reached.
func (e *Engine) freshen(ctx context.Context, fresh bool) bool {
	e.mu.Lock()
	conn := e.conn
	alive := conn == api.ConnConnected && time.Since(e.lastEvent) < aliveWindow
	canReconnect := time.Since(e.lastReconn) > reconnectPause
	reconnect := !fresh && !alive && conn != api.ConnInactive && canReconnect
	if reconnect {
		e.lastReconn = time.Now()
	}
	e.mu.Unlock()
	switch {
	case conn == api.ConnInactive:
		if err := e.reclaim(ctx); err != nil {
			return false
		}
	case reconnect:
		// The new connection reports itself through the event queue, after
		// Reconnect has returned. Until then the state still says
		// "connected" (the old, dead one), and a catch-up started on that
		// would be cut off when the queue catches up. So the old state is
		// dropped here, and the wait below is for the new connection.
		e.setConn(api.ConnConnecting)
		if err := e.phone.Reconnect(e.ctx); err != nil {
			e.log.Warn().Err(err).Msg("reconnect failed")
			e.setConn(conn) // nothing new is coming: as it was
			return false
		}
	}
	return e.waitFor(ctx, wakeConnectMax, func(c api.ConnState) bool { return c == api.ConnConnected })
}

// notificationReply sends a reply typed into a notification. It is an
// ordinary outgoing message: kept until it can be sent.
func (e *Engine) notificationReply(ctx context.Context, p api.NotificationReplyParams) (api.None, error) {
	text := strings.TrimSpace(p.Text)
	if text == "" {
		return api.None{}, nil
	}
	if err := e.enqueue(ctx, p.ConvID, false, []db.Out{{Text: text}}); err != nil {
		return api.None{}, err
	}
	if !e.desktop && e.phone.HasSession() {
		e.goSafely(func() {
			if e.freshen(e.ctx, false) {
				e.pump()
			}
		})
	}
	return api.None{}, nil
}

// notificationMarkRead is Mark as Read on a notification. It is written
// down first, and done once the phone can be reached and has said what the
// chat's newest message is, so "read" covers it.
func (e *Engine) notificationMarkRead(ctx context.Context, p api.ConvParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	if err := d.AddPendingRead(ctx, p.ConvID, time.Now()); err != nil {
		return api.None{}, err
	}
	e.goSafely(func() {
		if !e.phone.HasSession() || (!e.desktop && !e.freshen(e.ctx, false)) {
			return // done after the next connection
		}
		e.runPendingReads(d)
	})
	return api.None{}, nil
}

// runPendingReads carries out the Mark as Read taps that are waiting.
func (e *Engine) runPendingReads(d *db.DB) {
	_ = e.once("pending-reads", func() error {
		ids, err := d.PendingReads(e.ctx)
		if err != nil || len(ids) == 0 || e.guest || !e.connected() {
			return err
		}
		for _, id := range ids {
			c, err := d.Chat(e.ctx, id)
			if err != nil {
				return err
			}
			if c == nil {
				continue // not known yet: after the next list
			}
			last := c.LastMessageID
			if rows, err := d.Messages(e.ctx, id, 0, "", 1); err == nil && len(rows) > 0 && !rows[0].Timestamp.Before(c.LastMessageAt) {
				last = rows[0].ID
			}
			e.dismiss(id)
			if last != "" {
				ctx, cancel := e.req()
				err := e.phone.MarkRead(ctx, id, last)
				cancel()
				if err != nil {
					if !e.connected() {
						return err // again after the next connection
					}
					e.fail(e.explain(err))
				}
			}
			_ = d.ClearWantUnread(e.ctx, id)
			_ = d.SetUnread(e.ctx, id, false)
			_ = d.DonePendingRead(e.ctx, id)
			e.chatsChanged()
		}
		return nil
	})
}
