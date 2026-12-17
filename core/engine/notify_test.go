package engine

import (
	"errors"
	"fmt"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// announced drains the queue and lists what the app was told to show and
// take down: message ids, and "-chat" for a dismissal.
func (r *rig) announced() string {
	_, effects := r.drain()
	var out []string
	for _, e := range effects {
		switch e.Type {
		case api.EffectNotify:
			out = append(out, e.Notify.MessageID)
		case api.EffectDismiss:
			out = append(out, "-"+e.ConvID)
		}
	}
	return strings.Join(out, " ")
}

// notifiedOnly is announced without the dismissals.
func (r *rig) notifiedOnly() string {
	var out []string
	for _, id := range strings.Fields(r.announced()) {
		if !strings.HasPrefix(id, "-") {
			out = append(out, id)
		}
	}
	return strings.Join(out, " ")
}

func incoming(id, convID, text string, at time.Time) gm.Message {
	return gm.Message{ID: id, ConversationID: convID, SenderID: "p-" + convID, Text: text, Timestamp: at, Status: gm.StatusReceived}
}

// replay pushes a message the way the phone does after a reconnect.
func (r *rig) replay(m gm.Message) {
	r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &m, IsOld: true})
}

// ready starts an engine whose mark is in the past: time has moved on since
// it connected.
func ready(t *testing.T, desktop bool, prepare ...func(*rig)) *rig {
	r := start(t, desktop, prepare...)
	time.Sleep(time.Minute)
	synctest.Wait()
	r.drain()
	return r
}

func TestANewMessageIsAnnouncedWithWhatTheNotificationShows(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5), chat("g", 6, func(c *gm.Conversation) { c.IsGroup = true; c.Name = "Climbing" })))
		r.phone.Receive(incoming("m1", "c", "  dinner?  ", time.Now()))
		synctest.Wait()
		_, effects := r.drain()
		if len(effects) != 1 || effects[0].Type != api.EffectNotify || effects[0].Seq == 0 {
			t.Fatalf("%+v", effects)
		}
		n := *effects[0].Notify
		want := api.Notice{ConvID: "c", MessageID: "m1", ChatName: "Chat c", Sender: "Pat c", Body: "dinner?", At: n.At, Sound: true}
		if n != want {
			t.Fatalf("got %+v\nwant %+v", n, want)
		}
		// A picture in a group, with previews off.
		_, err := r.e.setSettings(bg, api.EngineSettings{Notifications: true, NotificationPreview: false})
		ok(t, err)
		r.drain()
		pic := incoming("m2", "g", "", time.Now())
		pic.Media = []gm.Media{{ID: "f", MimeType: "image/jpeg"}}
		r.phone.Receive(pic)
		synctest.Wait()
		_, effects = r.drain()
		n = *effects[0].Notify
		if !n.IsGroup || n.ChatName != "Climbing" || n.Body != "New message" || n.Sound || n.Sender != "Pat g" {
			t.Fatalf("%+v", n)
		}
		_, err = r.e.setSettings(bg, api.EngineSettings{Notifications: true, NotificationPreview: true})
		ok(t, err)
		pic.ID = "m3"
		r.phone.Receive(pic)
		synctest.Wait()
		_, effects = r.drain()
		eq(t, "body for a picture", effects[0].Notify.Body, "Photo")
	})
}

// From background_wake_test.dart.
func TestReplayedMessagesNewerThanTheMarkNotifyOnceOlderOnesDoNot(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5)))
		t0 := time.Now()
		m1 := incoming("m1", "c", "one", t0.Add(time.Second))
		r.phone.Receive(m1) // live
		r.replay(m1)        // the phone replays it
		r.replay(incoming("m0", "c", "history", t0.Add(-time.Hour)))
		r.replay(incoming("m2", "c", "missed while asleep", t0.Add(2*time.Second)))
		synctest.Wait()
		eq(t, "at once (replays are gathered for a moment first)", r.announced(), "m1")
		time.Sleep(replayWindow + 50*time.Millisecond)
		synctest.Wait()
		eq(t, "after the window", r.announced(), "m2")
		// A restart keeps the mark: replays of m2 stay quiet.
		r.restart(true)
		synctest.Wait()
		r.drain()
		r.replay(incoming("m2", "c", "missed while asleep", t0.Add(2*time.Second)))
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "after a restart", r.announced(), "")
	})
}

func TestABurstReplayedNewestFirstIsAnnouncedOldestFirst(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5)))
		t0 := time.Now()
		r.replay(incoming("m3", "c", "3", t0.Add(3*time.Second)))
		r.replay(incoming("m1", "c", "1", t0.Add(1*time.Second)))
		r.replay(incoming("m2", "c", "2", t0.Add(2*time.Second)))
		time.Sleep(replayWindow + 50*time.Millisecond)
		synctest.Wait()
		eq(t, "order", r.announced(), "m1 m2 m3")
	})
}

func TestAChatReportedReadClearsItsNotificationUnlessANewerMessageCame(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5)))
		t0 := time.Now()
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: ptrTo(incoming("m1", "c", "hi", t0.Add(time.Second)))})
		synctest.Wait()
		eq(t, "announced", r.announced(), "m1")
		// A report that predates the message doesn't clear it…
		before := chat("c", 0)
		before.LastMessageAt = t0
		r.phone.Push(gm.Event{Kind: gm.EvConversation, Conversation: &before})
		synctest.Wait()
		eq(t, "after an older report", r.announced(), "")
		// …one that includes it (read on the phone) does.
		after := chat("c", 0)
		after.LastMessageAt = t0.Add(time.Second)
		r.phone.Push(gm.Event{Kind: gm.EvConversation, Conversation: &after})
		synctest.Wait()
		eq(t, "after a report that covers it", r.announced(), "-c")
		// A notification left by an earlier run: unread becoming read clears it.
		r.phone.Update("c", func(c *gm.Conversation) { c.Unread = true })
		synctest.Wait()
		r.restart(true)
		synctest.Wait()
		r.drain()
		r.phone.Update("c", func(c *gm.Conversation) { c.Unread = false })
		synctest.Wait()
		eq(t, "after a restart", r.announced(), "-c")
		// A chat that was read all along: nothing to take down.
		r.phone.Update("c", func(c *gm.Conversation) { c.Name = "Renamed" })
		synctest.Wait()
		eq(t, "no change in unread", r.announced(), "")
	})
}

func ptrTo[T any](v T) *T { return &v }

func TestWhatIsNotAnnounced(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(
			chat("c", 5), chat("muted", 6, func(c *gm.Conversation) { c.Muted = true }),
			chat("spam", 7, func(c *gm.Conversation) { c.Blocked = true }),
		))
		ok(t, r.e.refreshFolder("spam"))
		now := time.Now()
		// Hide Alerts (as the phone has it), blocked chats.
		r.phone.Receive(incoming("a", "muted", "psst", now))
		r.phone.Receive(incoming("b", "spam", "you won", now))
		// My own messages, system lines, deleted ones.
		mine := incoming("d", "c", "from me", now)
		mine.FromMe, mine.Status = true, gm.StatusSent
		r.phone.Receive(mine)
		joined := incoming("e", "c", "Pat joined", now)
		joined.Status = gm.StatusTombstone
		r.phone.Receive(joined)
		synctest.Wait()
		eq(t, "announced", r.notifiedOnly(), "")
		// The chat on screen, unless asked for.
		r.show("c", true)
		r.drain()
		r.phone.Receive(incoming("f", "c", "you see this", time.Now()))
		synctest.Wait()
		eq(t, "the chat on screen", r.notifiedOnly(), "")
		_, err := r.e.setSettings(bg, api.EngineSettings{Notifications: true, NotifyWhenFocused: true})
		ok(t, err)
		r.phone.Receive(incoming("g", "c", "and this", time.Now()))
		synctest.Wait()
		eq(t, "with notify-when-focused", r.notifiedOnly(), "g")
		// Not on screen any more (the window lost focus): announced.
		r.show("c", false)
		_, err = r.e.setSettings(bg, api.EngineSettings{Notifications: true})
		ok(t, err)
		r.drain()
		r.phone.Receive(incoming("h", "c", "hello?", time.Now()))
		synctest.Wait()
		eq(t, "window not focused", r.notifiedOnly(), "h")
		// A change to a message from long ago (its full picture arriving).
		time.Sleep(10 * time.Minute)
		old := incoming("h", "c", "hello?", time.Now().Add(-10*time.Minute))
		old.Reactions = []gm.Reaction{{Emoji: "👍", ParticipantIDs: []string{"me"}}}
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &old})
		older := incoming("h0", "c", "delivered late", time.Now().Add(-11*time.Minute))
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &older})
		synctest.Wait()
		eq(t, "updates to old messages", r.notifiedOnly(), "")
		// Notifications off.
		_, err = r.e.setSettings(bg, api.EngineSettings{})
		ok(t, err)
		r.phone.Receive(incoming("i", "c", "anyone", time.Now()))
		synctest.Wait()
		eq(t, "notifications off", r.notifiedOnly(), "")
	})
}

// The system wakes the app because Google Messages showed a notification.
// The app may only take that notification down once its own are on screen.
func TestAWakeAnnouncesWhatWasMissedAndSaysWhenItIsDone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, false, with(chat("a", 5), chat("b", 6)))
		// Two messages arrive that are never pushed (the connection is dead).
		r.phone.Silent = true
		r.phone.Receive(incoming("a2", "a", "second", time.Now().Add(-time.Second)))
		r.phone.Receive(incoming("b1", "b", "other chat", time.Now().Add(-2*time.Second)))
		r.phone.Receive(incoming("a1", "a", "first", time.Now().Add(-3*time.Second)))
		r.phone.Silent = false
		time.Sleep(2 * time.Minute)
		res, err := r.e.wake(bg, api.WakeParams{})
		ok(t, err)
		_, effects := r.drain()
		var got []string
		var last int64
		for _, e := range effects {
			if e.Type == api.EffectNotify {
				got = append(got, e.Notify.MessageID)
				last = e.Seq
			}
		}
		eq(t, "announced, oldest first", strings.Join(got, " "), "a1 b1 a2")
		if !res.CaughtUp || res.EffectSeq != last {
			t.Fatalf("%+v, last notify effect %d", res, last)
		}
		// Asking again finds nothing new.
		res, err = r.e.wake(bg, api.WakeParams{})
		ok(t, err)
		eq(t, "a second wake", r.announced(), "")
	})
}

// A chat with something new that can't be fetched hasn't been seen, so the
// wake isn't caught up: Google's notification for it must stay. The next
// wake that can fetch it announces it.
func TestAWakeThatCannotFetchAChatKeepsTheNotification(t *testing.T) {
	for _, failing := range []int{1, 2} {
		t.Run(fmt.Sprint(failing, " of 2 chats failing"), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				r := ready(t, false, with(chat("a", 5), chat("b", 6)))
				r.phone.Silent = true
				r.phone.Receive(incoming("a1", "a", "first", time.Now().Add(-3*time.Second)))
				r.phone.Receive(incoming("b1", "b", "other chat", time.Now().Add(-2*time.Second)))
				r.phone.Silent = false
				time.Sleep(2 * time.Minute)
				errs := make([]error, failing)
				for i := range errs {
					errs[i] = errors.New("phone not responding")
				}
				r.phone.FailNext("FetchMessages", errs...)
				// Fresh: no reconnect, so this wake's catch-up is the only one.
				res, err := r.e.wake(bg, api.WakeParams{Fresh: true})
				ok(t, err)
				if res.CaughtUp {
					t.Fatalf("caught up with %d chats unfetched: %+v", failing, res)
				}
				synctest.Wait()
				r.drain()
				res, err = r.e.wake(bg, api.WakeParams{Fresh: true})
				ok(t, err)
				if !res.CaughtUp {
					t.Fatalf("second wake: %+v", res)
				}
				synctest.Wait()
				eq(t, "announced by the second wake", r.announced(), "a1 b1")
			})
		})
	}
}

func TestWakesDuringACatchUpRunOneMore(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, false, with(chat("a", 5)))
		r.phone.ResetCalls()
		r.phone.ListDelay = time.Second
		done := make(chan api.WakeResult, 3)
		for range 3 {
			go func() {
				res, _ := r.e.wake(bg, api.WakeParams{Fresh: true})
				done <- res
			}()
		}
		for range 3 {
			if res := <-done; !res.CaughtUp {
				t.Fatal("not caught up")
			}
		}
		synctest.Wait()
		// The later wakes may be for messages the first fetch missed: one
		// more catch-up, shared by both.
		eq(t, "catch-ups", strings.Count(listCounts(r), "25"), 2)
	})
}

// ---- from notification_actions_test.dart ----

func TestMarkAsReadOnANotification(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5)))
		r.phone.Receive(incoming("m9", "c", "hi", time.Now()))
		synctest.Wait()
		eq(t, "announced", r.announced(), "m9")
		r.phone.ResetCalls()
		_, err := r.e.notificationMarkRead(bg, api.ConvParams{ConvID: "c"})
		ok(t, err)
		synctest.Wait()
		eq(t, "request", fmt.Sprint(r.phone.Calls("MarkRead")), "[MarkRead[c m9]]")
		if r.chatOf("c").Unread {
			t.Fatal("still unread")
		}
		if got := r.announced(); !strings.Contains(got, "-c") {
			t.Fatalf("notification not taken down: %q", got)
		}
		// Done once.
		r.phone.SetState(gm.StateDisconnected, "")
		r.phone.SetState(gm.StateConnected, "")
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("MarkRead")), 1)
	})
}

func TestNotificationActionsBeforeTheConnectionIsUpRunOnceItConnects(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.phone.ResetCalls()
		_, err := r.e.notificationMarkRead(bg, api.ConvParams{ConvID: "c"})
		ok(t, err)
		_, err = r.e.notificationReply(bg, api.NotificationReplyParams{ConvID: "c", Text: "on my way"})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests while offline", len(r.phone.Calls("MarkRead"))+len(r.phone.Calls("SendText")), 0)
		// Also when the app is closed and opened in between.
		r.e.Shutdown()
		// Meanwhile a newer message arrived: "read" must cover it.
		r.phone.Silent = true
		r.phone.Receive(incoming("m10", "c", "where are you", time.Now()))
		r.phone.Silent = false
		r.q = api.NewQueue()
		r.open(true)
		time.Sleep(5 * time.Second)
		synctest.Wait()
		eq(t, "reply", sends(r), "on my way")
		eq(t, "read", fmt.Sprint(r.phone.Calls("MarkRead")), "[MarkRead[c m10]]")
		if r.chatOf("c").Unread {
			t.Fatal("still unread")
		}
	})
}

func TestOnAPhoneAnActionLongAfterTheMessageReconnectsAStaleConnectionFirst(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := ready(t, false, with(chat("c", 5, unread, func(c *gm.Conversation) { c.LastMessageID = "m9" })))
		time.Sleep(10 * time.Minute) // the socket has long been silent
		r.phone.ResetCalls()
		_, err := r.e.notificationMarkRead(bg, api.ConvParams{ConvID: "c"})
		ok(t, err)
		synctest.Wait()
		var order []string
		for _, c := range r.phone.Calls() {
			if c.Method == "Reconnect" || c.Method == "MarkRead" {
				order = append(order, c.Method)
			}
		}
		eq(t, "order", strings.Join(order, " "), "Reconnect MarkRead")
	})
}

// ---- settings ----

func TestSettingsAreKept(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		s, err := r.e.getSettings(bg, api.None{})
		ok(t, err)
		if !s.Notifications || !s.NotificationPreview || !s.NotificationSound || s.NotifyWhenFocused || !s.SendTypingIndicators || !s.DownloadHistory {
			t.Fatalf("defaults: %+v", s)
		}
		s.NotificationSound, s.NotifyWhenFocused = false, true
		_, err = r.e.setSettings(bg, s)
		ok(t, err)
		_, err = r.e.setUIPrefs(bg, api.UIPrefs{JSON: `{"theme":"dark"}`})
		ok(t, err)
		if _, err := r.e.setUIPrefs(bg, api.UIPrefs{JSON: `{nope`}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("bad JSON: %v", err)
		}
		r.restart(false)
		got, _ := r.e.getSettings(bg, api.None{})
		eq(t, "after a restart", got, s)
		prefs, _ := r.e.uiPrefs(bg, api.None{})
		eq(t, "ui prefs", prefs.JSON, `{"theme":"dark"}`)
	})
}

func TestTypingIndicatorsFollowBothSettings(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		typing := func(on bool) int {
			r.phone.ResetCalls()
			_, err := r.e.setTyping(bg, api.TypingParams{ConvID: "c", Typing: on})
			ok(t, err)
			synctest.Wait()
			return len(r.phone.Calls("SetTyping"))
		}
		eq(t, "by default", typing(true), 1)
		// Off on the phone (which then wouldn't show theirs either).
		r.phone.Push(gm.Event{Kind: gm.EvSettings, Settings: &gm.Settings{HasRCS: true, ShowTypingIndicators: false}})
		synctest.Wait()
		eq(t, "off on the phone", typing(true), 0)
		eq(t, "stopping is always sent", typing(false), 1)
		r.phone.Push(gm.Event{Kind: gm.EvSettings, Settings: &gm.Settings{HasRCS: true, ShowTypingIndicators: true}})
		synctest.Wait()
		_, err := r.e.setSettings(bg, api.EngineSettings{Notifications: true})
		ok(t, err)
		eq(t, "off here", typing(true), 0)
	})
}
