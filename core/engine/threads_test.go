package engine

import (
	"fmt"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// history puts n messages in a chat on the phone, a minute apart, the
// newest minutesAgo old. Ids are <prefix>1 (oldest) to <prefix>n.
func history(r *rig, convID, prefix string, n, minutesAgo int) {
	for i := 1; i <= n; i++ {
		r.phone.AddMessages(gm.Message{
			ID: fmt.Sprint(prefix, i), ConversationID: convID, SenderID: "p-" + convID, Text: fmt.Sprint("message ", prefix, i),
			Timestamp: time.Now().Add(-time.Duration(minutesAgo+n-i) * time.Minute),
		})
	}
}

func (r *rig) window(p api.ThreadWindowParams) api.ThreadWindow {
	r.t.Helper()
	w, err := r.e.threadWindow(bg, p)
	if err != nil {
		r.t.Fatal(err)
	}
	return w
}

func msgIDs(msgs []api.Message) string {
	var out []string
	for _, m := range msgs {
		out = append(out, m.ID)
	}
	return strings.Join(out, " ")
}

func (r *rig) show(convID string, foreground bool) {
	r.t.Helper()
	if _, err := r.e.setPresence(bg, api.PresenceParams{Foreground: foreground, VisibleConvID: convID}); err != nil {
		r.t.Fatal(err)
	}
	synctest.Wait()
}

func fetches(r *rig) string {
	var out []string
	for _, c := range r.phone.Calls("FetchMessages") {
		out = append(out, fmt.Sprint(c.Args[0], "/", c.Args[1], "/", c.Args[2]))
	}
	return strings.Join(out, " ")
}

func TestOpeningAChatFetchesItAndMarksItRead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5, unread)), func(r *rig) { history(r, "a", "m", 3, 5) })
		r.phone.ResetCalls()
		eq(t, "before it is opened", msgIDs(r.window(api.ThreadWindowParams{ConvID: "a"}).Messages), "")
		r.show("a", true)
		eq(t, "fetch", fetches(r), "a/50/")
		w := r.window(api.ThreadWindowParams{ConvID: "a"})
		eq(t, "messages, newest first", msgIDs(w.Messages), "m3 m2 m1")
		if !w.ReachedEnd || !w.ReachedStart || w.LoadingOlder {
			t.Fatalf("%+v", w)
		}
		m := w.Messages[0]
		if m.Key != "m3" || m.Text != "message m3" || m.SenderName != "Pat a" || m.FromMe || m.Status != api.StatusReceived ||
			m.Transport != api.TransportRCS || !m.CanReply || m.ConvID != "a" {
			t.Fatalf("%+v", m)
		}
		eq(t, "read receipt", fmt.Sprint(r.phone.Calls("MarkRead")), "[MarkRead[a m3]]")
		if r.chatOf("a").Unread {
			t.Fatal("still unread")
		}
	})
}

// Only a chat on screen counts as read: one left open in a closed or
// backgrounded app sends no read receipt until the user comes back.
func TestNoReadReceiptWhileTheAppIsNotOnScreen(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5)))
		r.show("a", true)
		r.show("a", false) // window loses focus with the chat still open
		r.phone.ResetCalls()
		got := r.phone.Receive(gm.Message{ConversationID: "a", Text: "hello?", Timestamp: time.Now()})
		synctest.Wait()
		eq(t, "read receipts while away", len(r.phone.Calls("MarkRead")), 0)
		if !r.chatOf("a").Unread {
			t.Fatal("not unread")
		}
		r.show("a", true)
		eq(t, "read receipt on coming back", fmt.Sprint(r.phone.Calls("MarkRead")), fmt.Sprintf("[MarkRead[a %s]]", got.ID))
		if r.chatOf("a").Unread {
			t.Fatal("still unread")
		}
		// On screen: a new message is read as it arrives.
		r.phone.ResetCalls()
		got = r.phone.Receive(gm.Message{ConversationID: "a", Text: "there you are", Timestamp: time.Now()})
		synctest.Wait()
		eq(t, "read receipt while watching", fmt.Sprint(r.phone.Calls("MarkRead")), fmt.Sprintf("[MarkRead[a %s]]", got.ID))
		if r.chatOf("a").Unread {
			t.Fatal("unread though it is on screen")
		}
	})
}

func TestAPushedMessageMovesTheChatsRow(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5), chat("b", 1)))
		eq(t, "inbox", r.inbox(), "b a")
		r.drain()
		// Only the message is pushed; the chat's own update is lost.
		x1 := gm.Message{
			ID: "x1", ConversationID: "a", Timestamp: time.Now(), Status: gm.StatusReceived,
			Media: []gm.Media{{ID: "f1", MimeType: "image/jpeg"}, {ID: "f2", MimeType: "image/png"}},
		}
		r.phone.AddMessages(x1)
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &x1})
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "a b")
		a := r.chatOf("a")
		if a.Preview != "2 Photos" || !a.Unread || a.LastMessageID != "x1" || a.PreviewFromMe {
			t.Fatalf("%+v", a)
		}
		scopes, _ := r.drain()
		for _, want := range []string{"chats", "thread:a", "status"} {
			if !slices.Contains(scopes, want) {
				t.Fatalf("dirty %v, want %s among them", scopes, want)
			}
		}
		// Read, then the same message changes (a reaction): not unread again.
		r.show("a", true)
		r.show("", false)
		x1.Reactions = []gm.Reaction{{Emoji: "👍", ParticipantIDs: []string{"me"}}}
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &x1})
		synctest.Wait()
		if r.chatOf("a").Unread {
			t.Fatal("a change to an old message made the chat unread")
		}
		m := r.window(api.ThreadWindowParams{ConvID: "a"}).Messages[0]
		if len(m.Reactions) != 1 || !m.Reactions[0].Mine || len(m.Attachments) != 2 || m.Attachments[1].Index != 1 {
			t.Fatalf("%+v", m)
		}
		// An older message arriving late doesn't take the row back in time.
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &gm.Message{
			ID: "x0", ConversationID: "a", Timestamp: time.Now().Add(-time.Hour), Status: gm.StatusReceived, Text: "late",
		}})
		synctest.Wait()
		eq(t, "preview", r.chatOf("a").Preview, "2 Photos")
	})
}

func TestAMessageInAnUnknownChatFetchesTheChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		r.phone.AddChat(chat("new", 0))
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &gm.Message{ID: "n1", ConversationID: "new", Timestamp: time.Now(), Text: "hi"}})
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "new")
	})
}

func TestThreadChangesReportsOnlyWhatChanged(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5)), func(r *rig) { history(r, "a", "m", 5, 5) })
		r.show("a", true)
		w := r.window(api.ThreadWindowParams{ConvID: "a", Limit: 3})
		eq(t, "window", msgIDs(w.Messages), "m5 m4 m3")
		if w.ReachedStart {
			t.Fatal("older messages are stored")
		}
		changes := func(since int64, oldest string) api.ThreadChanges {
			c, err := r.e.threadChanges(bg, api.ThreadChangesParams{ConvID: "a", SinceRev: since, OldestID: oldest})
			ok(t, err)
			return c
		}
		eq(t, "nothing since the window", msgIDs(changes(w.Rev, "m3").Changed), "")
		// Fetching the same messages again changes nothing and redraws nothing.
		r.drain()
		ok(t, r.e.fetchLatest("a", latestCount, true))
		if scopes, _ := r.drain(); slices.Contains(scopes, "thread:a") {
			t.Fatal("an unchanged chat was marked dirty")
		}
		eq(t, "after a refetch", msgIDs(changes(w.Rev, "m3").Changed), "")
		// A new message, and changes to one inside and one outside the window.
		r.phone.Receive(gm.Message{ID: "m6", ConversationID: "a", Timestamp: time.Now(), Text: "new"})
		for _, id := range []string{"m4", "m1"} {
			old := r.phone.Messages("a")
			i := slices.IndexFunc(old, func(m gm.Message) bool { return m.ID == id })
			edited := old[i]
			edited.Reactions = []gm.Reaction{{Emoji: "❤️", ParticipantIDs: []string{"p-a"}}}
			r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &edited})
		}
		synctest.Wait()
		c := changes(w.Rev, "m3")
		eq(t, "changes", msgIDs(c.Changed), "m6 m4")
		if c.Rev <= w.Rev {
			t.Fatalf("rev %d after %d", c.Rev, w.Rev)
		}
		eq(t, "asked again from there", msgIDs(changes(c.Rev, "m3").Changed), "")
		eq(t, "without a lower bound", msgIDs(changes(w.Rev, "").Changed), "m6 m4 m1")
	})
}

func TestScrollingUpLoadsOlderMessagesFromThePhone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5)), func(r *rig) { history(r, "a", "m", 120, 5) })
		r.show("a", true)
		w := r.window(api.ThreadWindowParams{ConvID: "a", Limit: 200})
		eq(t, "stored after opening", len(w.Messages), 50)
		if w.ReachedStart {
			t.Fatal("the phone has more")
		}
		oldest := w.Messages[len(w.Messages)-1].ID
		eq(t, "oldest", oldest, "m71")
		eq(t, "nothing older stored yet", len(r.window(api.ThreadWindowParams{ConvID: "a", Before: oldest}).Messages), 0)

		r.phone.ResetCalls()
		r.phone.FetchDelay = time.Second
		r.drain()
		for range 2 { // asking twice while one is on its way makes one request
			_, err := r.e.loadOlder(bg, api.ConvParams{ConvID: "a"})
			ok(t, err)
		}
		synctest.Wait()
		if !r.window(api.ThreadWindowParams{ConvID: "a"}).LoadingOlder {
			t.Fatal("not shown as loading")
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		eq(t, "requests", fetches(r), "a/50/m71")
		if scopes, _ := r.drain(); !slices.Contains(scopes, "thread:a") {
			t.Fatal("the app wasn't told")
		}
		older := r.window(api.ThreadWindowParams{ConvID: "a", Before: oldest})
		eq(t, "older page", len(older.Messages), 50)
		eq(t, "its newest", older.Messages[0].ID, "m70")
		if older.ReachedStart || older.ReachedEnd || older.LoadingOlder {
			t.Fatalf("%+v", older)
		}
		// The last page reaches the start; after that nothing more is asked.
		r.phone.FetchDelay = 0
		_, err := r.e.loadOlder(bg, api.ConvParams{ConvID: "a"})
		ok(t, err)
		synctest.Wait()
		last := r.window(api.ThreadWindowParams{ConvID: "a", Before: "m21"})
		eq(t, "last page", len(last.Messages), 20)
		if !last.ReachedStart {
			t.Fatal("the start wasn't noticed")
		}
		r.phone.ResetCalls()
		_, err = r.e.loadOlder(bg, api.ConvParams{ConvID: "a"})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests once everything is here", fetches(r), "")
	})
}

// A chat opened again after a long time away must not show the newest
// messages directly above old ones with a silent hole in between.
func TestOpeningAChatClosesTheGapToWhatIsStored(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 500)), func(r *rig) { history(r, "a", "old", 30, 500) })
		r.show("a", true)
		r.show("", true)
		eq(t, "stored", len(r.window(api.ThreadWindowParams{ConvID: "a", Limit: 200}).Messages), 30)
		history(r, "a", "new", 120, 1) // arrived while away, nothing pushed
		r.phone.ResetCalls()
		r.show("a", true)
		eq(t, "requests", fetches(r), "a/50/ a/50/new71 a/50/new21")
		w := r.window(api.ThreadWindowParams{ConvID: "a", Limit: 200})
		eq(t, "stored", len(w.Messages), 150)
		if !w.ReachedStart {
			t.Fatal("the start was reached")
		}
	})
}

func TestAWindowAroundAMessageAndPagingDown(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5)), func(r *rig) { history(r, "a", "m", 40, 5) })
		r.show("a", true)
		w := r.window(api.ThreadWindowParams{Around: "m10", Limit: 12})
		eq(t, "around", msgIDs(w.Messages), "m18 m17 m16 m15 m14 m13 m12 m11 m10 m9 m8 m7")
		if w.ReachedEnd || w.ReachedStart || w.ConvID != "a" {
			t.Fatalf("%+v", w)
		}
		down := r.window(api.ThreadWindowParams{ConvID: "a", After: "m18", Limit: 30})
		eq(t, "newest after paging down", down.Messages[0].ID, "m40")
		eq(t, "paged down", len(down.Messages), 22)
		if !down.ReachedEnd {
			t.Fatal("the end was reached")
		}
		// A change above the window isn't reported to a window that doesn't reach it.
		r.phone.Receive(gm.Message{ID: "m41", ConversationID: "a", Timestamp: time.Now(), Text: "new"})
		synctest.Wait()
		c, err := r.e.threadChanges(bg, api.ThreadChangesParams{ConvID: "a", SinceRev: w.Rev, OldestID: "m7", NewestID: "m18"})
		ok(t, err)
		eq(t, "changes inside the window", msgIDs(c.Changed), "")
		if _, err := r.e.threadWindow(bg, api.ThreadWindowParams{ConvID: "a", Around: "nope"}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("unknown message: %v", err)
		}
	})
}

func TestRepliesOnlyOnRCS(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5), chat("s", 6, func(c *gm.Conversation) { c.IsRCS = false })))
		r.phone.AddMessages(
			gm.Message{ID: "r1", ConversationID: "a", Timestamp: time.Now().Add(-3 * time.Minute), Text: "rcs"},
			gm.Message{ID: "r2", ConversationID: "a", Timestamp: time.Now().Add(-2 * time.Minute), Text: "sms in an rcs chat", Transport: "sms"},
			gm.Message{ID: "r3", ConversationID: "a", Timestamp: time.Now().Add(-time.Minute), Text: "Pat joined", Status: gm.StatusTombstone},
			gm.Message{ID: "s1", ConversationID: "s", Timestamp: time.Now().Add(-time.Minute), Text: "sms", Transport: "sms"},
		)
		r.show("a", true)
		r.show("s", true)
		var got []string
		for _, id := range []string{"a", "s"} {
			for _, m := range r.window(api.ThreadWindowParams{ConvID: id}).Messages {
				got = append(got, fmt.Sprint(m.ID, "=", m.CanReply))
			}
		}
		eq(t, "can reply", strings.Join(got, " "), "r3=false r2=false r1=true s1=false")
	})
}

// A computer that isn't the active device shows what it has and leaves the
// phone's attention where it is.
func TestAnInactiveDesktopDoesNotFetchOnOpening(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5, unread)), func(r *rig) { history(r, "a", "m", 3, 5) })
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		r.phone.ResetCalls()
		r.show("a", true)
		eq(t, "requests", len(r.phone.Calls()), 0)
	})
}

func TestAPhoneOnScreenTakesTheSlotToOpenAChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, false, with(chat("a", 5, unread)), func(r *rig) { history(r, "a", "m", 3, 5) })
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		r.show("a", true)
		if r.calls("Reactivate") == 0 || r.calls("MarkRead") != 1 {
			t.Fatalf("reactivates %d, mark-reads %d", r.calls("Reactivate"), r.calls("MarkRead"))
		}
		eq(t, "messages", len(r.window(api.ThreadWindowParams{ConvID: "a"}).Messages), 3)
	})
}

// While the phone says it is holding pushes back, the engine asks instead
// of waiting.
func TestPollingWhileThePhoneThrottlesPushes(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5)))
		r.show("a", true)
		r.phone.Silent = true
		r.phone.Push(gm.Event{Kind: gm.EvState, State: gm.StateConnected}) // (state events still pass)
		r.phone.Silent = false
		r.phone.Push(gm.Event{Kind: gm.EvThrottle, Throttled: true})
		r.phone.Silent = true
		synctest.Wait()
		// A message arrives that is never pushed.
		r.phone.AddMessages(gm.Message{ID: "quiet", ConversationID: "a", Timestamp: time.Now(), Text: "anyone?"})
		time.Sleep(throttlePoll + time.Second)
		synctest.Wait()
		eq(t, "found by asking", r.window(api.ThreadWindowParams{ConvID: "a"}).Messages[0].ID, "quiet")
		// Told that it is over: the asking stops.
		r.phone.Silent = false
		r.phone.Push(gm.Event{Kind: gm.EvThrottle, Throttled: false})
		synctest.Wait()
		r.phone.ResetCalls()
		time.Sleep(3 * throttlePoll)
		synctest.Wait()
		eq(t, "requests afterwards", len(r.phone.Calls()), 0)
	})
}

func TestCatchUpBringsTheOpenChatUpToDate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, false, with(chat("a", 5)))
		r.show("a", true)
		r.show("a", false) // the app goes to the background with the chat open
		time.Sleep(time.Minute)
		r.phone.Silent = true
		r.phone.Receive(gm.Message{ID: "missed", ConversationID: "a", Timestamp: time.Now(), Text: "you there?"})
		r.phone.Silent = false
		r.phone.ResetCalls()
		res, err := r.e.wake(bg, api.WakeParams{})
		ok(t, err)
		if !res.CaughtUp {
			t.Fatal("not caught up")
		}
		eq(t, "newest stored", r.window(api.ThreadWindowParams{ConvID: "a"}).Messages[0].ID, "missed")
		eq(t, "read receipts from the background", len(r.phone.Calls("MarkRead")), 0)
		if !r.chatOf("a").Unread {
			t.Fatal("not unread")
		}
	})
}

// The dev tool beside the running app reads through that app's sign-in. It
// must leave no trace on the phone.
func TestAGuestOnlyReads(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 5, unread)), func(r *rig) { r.guest = true; history(r, "a", "m", 3, 5) })
		eq(t, "inbox", r.inbox(), "a")
		r.show("a", true)
		eq(t, "messages read", len(r.window(api.ThreadWindowParams{ConvID: "a"}).Messages), 3)
		_, err := r.e.setMuted(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		r.phone.Receive(gm.Message{ConversationID: "a", Text: "new", Timestamp: time.Now()})
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		time.Sleep(10 * time.Minute)
		synctest.Wait()
		for _, c := range r.phone.Calls() {
			switch c.Method {
			case "Connect", "ListConversations", "FetchMessages", "FetchConversation", "ListContacts", "ListTopContacts":
			default:
				t.Fatalf("a guest asked the phone to %s", c)
			}
		}
	})
}
