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

// ---- helpers ----

// chat makes a conversation whose last message was minutesAgo.
func chat(id string, minutesAgo int, change ...func(*gm.Conversation)) gm.Conversation {
	c := gm.Conversation{
		ID: id, Name: "Chat " + id, IsRCS: true, LastMessageAt: time.Now().Add(-time.Duration(minutesAgo) * time.Minute),
		Participants: []gm.Participant{
			{ID: "me", Name: "Me", IsMe: true, IsVisible: true},
			{ID: "p-" + id, Name: "Pat", FullName: "Pat " + id, Number: "+1555" + id, IsVisible: true},
		},
	}
	for _, f := range change {
		f(&c)
	}
	return c
}

func archived(c *gm.Conversation) { c.Archived = true }
func unread(c *gm.Conversation)   { c.Unread = true }
func pinned(c *gm.Conversation)   { c.Pinned = true }

// with puts chats on the phone before the engine starts.
func with(chats ...gm.Conversation) func(*rig) {
	return func(r *rig) {
		for _, c := range chats {
			r.phone.AddChat(c)
		}
	}
}

func (r *rig) list(folder api.Folder) api.ChatList {
	r.t.Helper()
	l, err := r.e.chatList(bg, api.ChatListParams{Folder: folder})
	if err != nil {
		r.t.Fatal(err)
	}
	return l
}

func ids(chats []api.Chat) string {
	var out []string
	for _, c := range chats {
		out = append(out, c.ID)
	}
	return strings.Join(out, " ")
}

func (r *rig) inbox() string   { return ids(r.list(api.FolderInbox).Chats) }
func (r *rig) pins() string    { return ids(r.list(api.FolderInbox).Pinned) }
func (r *rig) archive() string { return ids(r.list(api.FolderArchive).Chats) }

func (r *rig) chatOf(id string) *api.Chat {
	r.t.Helper()
	res, err := r.e.chat(bg, api.ConvParams{ConvID: id})
	if err != nil {
		r.t.Fatal(err)
	}
	return res.Chat
}

// drain empties the queue: the scopes marked dirty and the effects.
func (r *rig) drain() (scopes []string, effects []api.Effect) {
	for {
		ev, ok := r.q.Next(0)
		if !ok {
			return
		}
		if ev.Dirty != nil {
			scopes = append(scopes, ev.Dirty.Scopes...)
		}
		if ev.Effect != nil {
			effects = append(effects, *ev.Effect)
		}
	}
}

// restart stops the engine and opens it again on the same data, with the
// phone unreachable unless connect is set (so only what was stored shows).
func (r *rig) restart(connect bool) {
	r.t.Helper()
	r.e.Shutdown()
	r.phone.Session = connect
	r.q = api.NewQueue()
	r.open(true)
}

func ok(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func eq[T comparable](t *testing.T, what string, got, want T) {
	t.Helper()
	if got != want {
		t.Fatalf("%s: got %v, want %v", what, got, want)
	}
}

func listCounts(r *rig) string {
	var out []string
	for _, c := range r.phone.Calls("ListConversations") {
		if c.Args[0] == gm.FolderInbox {
			out = append(out, fmt.Sprint(c.Args[1]))
		}
	}
	slices.Sort(out)
	return strings.Join(out, " ")
}

// ---- from startup_test.dart ----

func TestConnectingAsksForTheNewestChatsAlongsideTheFullList(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)), func(r *rig) { r.phone.ListDelay = time.Second })
		// Both lists are on their way before either has answered.
		eq(t, "lists asked for", listCounts(r), "150 25")
		eq(t, "shown before the phone answers", r.inbox(), "")
		if !r.list(api.FolderInbox).Loading {
			t.Fatal("an empty inbox with a list on its way should say it is loading")
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "a b")
		if r.list(api.FolderInbox).Loading {
			t.Fatal("still loading")
		}
	})
}

func TestCallersWantingTheSameListShareOneRequest(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1)))
		r.phone.ResetCalls()
		r.phone.ListDelay = time.Second
		done := make(chan error, 2)
		go func() { done <- r.e.refreshInbox(allChats) }()
		go func() { done <- r.e.refreshInbox(allChats) }()
		synctest.Wait()
		eq(t, "requests", listCounts(r), "150")
		ok(t, <-done)
		ok(t, <-done)
		// Done: the next call asks again.
		ok(t, r.e.refreshInbox(allChats))
		eq(t, "requests", listCounts(r), "150 150")
	})
}

func TestCatchUpFetchesTheUnreadChatsTogether(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("old", 60, unread)))
		// Three chats get a message after this device last looked.
		time.Sleep(time.Minute)
		for _, id := range []string{"a", "b", "c"} {
			r.phone.AddChat(chat(id, 0, unread))
			r.phone.AddMessages(gm.Message{ConversationID: id, Text: "hi", Timestamp: time.Now()})
		}
		r.phone.AddChat(chat("read", 0))
		r.phone.ResetCalls()
		r.phone.FetchDelay = time.Second
		done := make(chan error, 1)
		go func() { done <- r.e.catchUp(bg) }()
		synctest.Wait()
		// All three are asked for before any has answered; the chat that was
		// unread before, and the one that is read, are not.
		var asked []string
		for _, c := range r.phone.Calls("FetchMessages") {
			asked = append(asked, fmt.Sprint(c.Args[0], "/", c.Args[1]))
		}
		slices.Sort(asked)
		eq(t, "fetches in flight", strings.Join(asked, " "), "a/10 b/10 c/10")
		ok(t, <-done)
		synctest.Wait()
		eq(t, "lists", listCounts(r), "150 25")
		w, err := r.e.threadWindow(bg, api.ThreadWindowParams{ConvID: "a"})
		ok(t, err)
		eq(t, "messages stored for a", len(w.Messages), 1)
	})
}

// ---- from archive_test.dart ----

func TestArchivePagesThroughEveryPage(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, func(r *rig) {
			r.phone.AddChat(chat("inbox1", 1))
			for i := range 250 {
				r.phone.AddChat(chat(fmt.Sprintf("a%03d", i), 10+i, archived))
			}
		})
		r.phone.ResetCalls()
		ok(t, r.e.refreshFolder("archive"))
		pages := 0
		for _, c := range r.phone.Calls("ListConversations") {
			if c.Args[0] == gm.FolderArchive {
				pages++
			}
		}
		eq(t, "pages", pages, 3)
		eq(t, "archived", len(r.list(api.FolderArchive).Chats), 250)
		eq(t, "first archived", r.list(api.FolderArchive).Chats[0].ID, "a000")
		eq(t, "inbox", r.inbox(), "inbox1")
		// Stored for the next launch.
		r.restart(false)
		eq(t, "archived after a restart", len(r.list(api.FolderArchive).Chats), 250)
	})
}

func TestArchiveAndUnarchive(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)))
		_, err := r.e.setArchived(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		eq(t, "inbox at once", r.inbox(), "b")
		synctest.Wait()
		if !r.phone.Chat("a").Archived {
			t.Fatal("the phone wasn't asked")
		}
		eq(t, "archive", r.archive(), "a")
		_, err = r.e.setArchived(bg, api.FlagParams{ConvID: "a", On: false})
		ok(t, err)
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "a b")
		eq(t, "archive", r.archive(), "")
		if r.phone.Chat("a").Archived {
			t.Fatal("still archived on the phone")
		}
	})
}

func TestArchivedStaysArchivedAfterARestartWithoutThePhonesUpdate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1)))
		// The phone's "conversation changed" update never comes.
		r.phone.Silent = true
		_, err := r.e.setArchived(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		r.restart(false)
		eq(t, "inbox", r.inbox(), "")
		eq(t, "archive", r.archive(), "a")
	})
}

func TestChatsThatLeftTheInboxElsewhereAreFound(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("x", 1), chat("gone", 5), chat("dead", 10), chat("y", 60), chat("old", 600)))
		eq(t, "inbox", r.inbox(), "x gone dead y old")
		// While this device wasn't listening: "gone" was archived on the
		// phone, "dead" and "old" were deleted there.
		r.phone.AddChat(chat("gone", 5, archived))
		r.phone.Remove("dead")
		r.phone.Remove("old")
		r.phone.ResetCalls()
		ok(t, r.e.refreshInbox(allChats))
		synctest.Wait()
		// "gone" and "dead" should have been between x and y in the phone's
		// list and weren't. The archive was read, which found one; the phone
		// was asked about the other and has no such chat.
		eq(t, "archive", r.archive(), "gone")
		eq(t, "asked about", fmt.Sprint(r.phone.Calls("FetchConversation")), "[FetchConversation[dead]]")
		// "old" is older than anything listed, so its absence says nothing.
		eq(t, "inbox", r.inbox(), "x y old")
		if r.chatOf("dead") != nil {
			t.Fatal("a chat deleted on the phone is still here")
		}
		// Not looked for again on every refresh.
		r.phone.ResetCalls()
		ok(t, r.e.refreshInbox(allChats))
		synctest.Wait()
		eq(t, "requests on the next refresh", len(r.phone.Calls()), 1)
	})
}

func TestAChatDeletedOnThePhoneLeavesTheInbox(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)))
		_, err := r.e.setPinned(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		r.phone.Update("a", func(c *gm.Conversation) { c.Deleted = true })
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "b")
		eq(t, "pins", r.pins(), "")
	})
}

func TestBlockingMovesAChatToSpam(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("s1", 5, func(c *gm.Conversation) { c.Blocked = true })))
		_, err := r.e.setPinned(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		_, err = r.e.setBlocked(bg, api.BlockParams{ConvID: "a", Blocked: true, Report: true})
		ok(t, err)
		eq(t, "inbox", r.inbox(), "")
		eq(t, "pins (a blocked chat loses its pin)", r.pins(), "")
		synctest.Wait()
		eq(t, "request", fmt.Sprint(r.phone.Calls("SetBlocked")), "[SetBlocked[a true true]]")
		ok(t, r.e.refreshFolder("spam"))
		eq(t, "spam", ids(r.list(api.FolderSpam).Chats), "a s1")
		_, err = r.e.setBlocked(bg, api.BlockParams{ConvID: "a", Blocked: false})
		ok(t, err)
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "a")
		eq(t, "spam", ids(r.list(api.FolderSpam).Chats), "s1")
	})
}

func TestDeletingAChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)))
		_, err := r.e.deleteChat(bg, api.ConvParams{ConvID: "a"})
		ok(t, err)
		eq(t, "inbox at once", r.inbox(), "b")
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("DeleteConversation")), 1)
		r.restart(false)
		eq(t, "inbox after a restart", r.inbox(), "b")
		if _, err := r.e.deleteChat(bg, api.ConvParams{ConvID: "a"}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("deleting it again: %v", err)
		}
	})
}

// ---- hide alerts and unread now live on the phone ----

func TestHideAlertsReachesThePhone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1, unread), chat("b", 2, unread)))
		eq(t, "unread chats", r.e.Status().UnreadChats, 2)
		_, err := r.e.setMuted(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		if !r.chatOf("a").Muted {
			t.Fatal("not shown as muted at once")
		}
		synctest.Wait()
		if !r.phone.Chat("a").Muted {
			t.Fatal("the phone wasn't told")
		}
		eq(t, "unread chats that aren't muted", r.e.Status().UnreadChats, 1)
		// Muted on the phone instead: shows here.
		r.phone.Update("b", func(c *gm.Conversation) { c.Muted = true })
		synctest.Wait()
		if !r.chatOf("b").Muted {
			t.Fatal("a mute made on the phone didn't show")
		}
	})
}

// The phone answers "success" to requests it doesn't act on. The connection
// layer reads the chat back; when the change isn't there, it is undone here
// and the user is told.
func TestAChangeThePhoneDidNotMakeIsUndone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1)))
		r.drain()
		r.phone.IgnoreActions = true
		_, err := r.e.setMuted(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		if r.chatOf("a").Muted {
			t.Fatal("still shown as muted")
		}
		_, effects := r.drain()
		if len(effects) != 1 || effects[0].Type != api.EffectError || !strings.Contains(effects[0].Text, "hide alerts") {
			t.Fatalf("effects: %+v", effects)
		}
		// And not tried again.
		r.phone.ResetCalls()
		r.e.signalWants()
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("SetMuted")), 0)
	})
}

func TestAListAskedForBeforeAChangeDoesNotUndoIt(t *testing.T) {
	// Whether or not the phone's own update about the change arrives first.
	for _, pushed := range []bool{false, true} {
		t.Run(fmt.Sprint("update pushed: ", pushed), func(t *testing.T) { staleList(t, pushed) })
	}
}

func staleList(t *testing.T, pushed bool) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)))
		r.phone.Silent = !pushed
		r.phone.ListDelay = 5 * time.Second
		go r.e.refreshInbox(allChats) // as the phone has it now: not archived
		synctest.Wait()
		_, err := r.e.setArchived(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		eq(t, "inbox", r.inbox(), "b")
		time.Sleep(6 * time.Second) // the old list arrives
		synctest.Wait()
		eq(t, "inbox after the old list", r.inbox(), "b")
		// A list asked for after the change is the phone's word again:
		// unarchived there meanwhile, and the list says so.
		r.phone.ListDelay = 0
		ok(t, r.e.refreshInbox(allChats))
		eq(t, "inbox after a newer list", r.inbox(), "b")
		r.phone.AddChat(chat("a", 1))
		ok(t, r.e.refreshInbox(allChats))
		eq(t, "inbox after the phone changed it", r.inbox(), "a b")
	})
}

func TestAChangeMadeOfflineIsSentWhenConnected(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		_, err := r.e.setMuted(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests while offline", len(r.phone.Calls("SetMuted")), 0)
		if !r.chatOf("a").Muted {
			t.Fatal("not shown")
		}
		// Also across a restart.
		r.restart(true)
		synctest.Wait()
		if !r.phone.Chat("a").Muted || !r.chatOf("a").Muted {
			t.Fatal("not sent after connecting")
		}
		eq(t, "requests", len(r.phone.Calls("SetMuted")), 1)
	})
}

func TestMarkUnreadAndReadReachThePhone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1, func(c *gm.Conversation) { c.LastMessageID = "m9" })))
		_, err := r.e.setRead(bg, api.FlagParams{ConvID: "a", On: false})
		ok(t, err)
		if !r.chatOf("a").Unread {
			t.Fatal("not shown as unread at once")
		}
		synctest.Wait()
		if !r.phone.Chat("a").Unread {
			t.Fatal("the phone wasn't told")
		}
		_, err = r.e.setRead(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		eq(t, "mark read", fmt.Sprint(r.phone.Calls("MarkRead")), "[MarkRead[a m9]]")
		if r.chatOf("a").Unread || r.phone.Chat("a").Unread {
			t.Fatal("still unread")
		}
		// Already read: nothing to ask.
		_, err = r.e.setRead(bg, api.FlagParams{ConvID: "a", On: true})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("MarkRead")), 1)
	})
}

// ---- from local_state_test.dart ----

func pin(r *rig, id string, on bool) error {
	_, err := r.e.setPinned(bg, api.FlagParams{ConvID: id, On: on})
	return err
}

func TestPinsPersistReorderAndLeaveTheMainList(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2), chat("c", 3)))
		ok(t, pin(r, "c", true))
		ok(t, pin(r, "a", true))
		eq(t, "pins", r.pins(), "c a")
		eq(t, "inbox", r.inbox(), "b")
		if !r.chatOf("a").Pinned || r.chatOf("b").Pinned {
			t.Fatal("the pinned flag is wrong")
		}
		_, err := r.e.movePin(bg, api.MovePinParams{ConvID: "a", ToIndex: 0})
		ok(t, err)
		eq(t, "pins", r.pins(), "a c")
		r.restart(false)
		eq(t, "pins after a restart", r.pins(), "a c")
		ok(t, pin(r, "a", false))
		eq(t, "pins", r.pins(), "c")
		eq(t, "inbox", r.inbox(), "a b")
	})
}

func TestPinLimitIsNine(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, func(r *rig) {
			for i := range 10 {
				r.phone.AddChat(chat(fmt.Sprint("c", i), i))
			}
		})
		for i := range 9 {
			ok(t, pin(r, fmt.Sprint("c", i), true))
		}
		if err := pin(r, "c9", true); api.CodeOf(err) != api.ErrLimit {
			t.Fatalf("the tenth pin: %v", err)
		}
		eq(t, "pins", len(r.list(api.FolderInbox).Pinned), 9)
	})
}

func TestGooglePinSync(t *testing.T) {
	t.Run("chats pinned on the phone are added after the local order", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, true, with(chat("a", 1), chat("g1", 2, pinned), chat("g2", 3, pinned)))
			eq(t, "pins", r.pins(), "g1 g2")
			ok(t, pin(r, "a", true))
			r.phone.AddChat(chat("g3", 4, pinned))
			ok(t, r.e.refreshInbox(allChats))
			eq(t, "pins", r.pins(), "g1 g2 a g3")
		})
	})
	t.Run("reordering survives a restart and a resync", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, true, with(chat("g1", 2, pinned), chat("g2", 3, pinned)))
			_, err := r.e.movePin(bg, api.MovePinParams{ConvID: "g2", ToIndex: 0})
			ok(t, err)
			r.restart(true)
			synctest.Wait()
			eq(t, "pins", r.pins(), "g2 g1")
		})
	})
	t.Run("unpinned on the phone: removed; missing from the list: kept", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, true, with(chat("g1", 2, pinned), chat("g2", 3, pinned)))
			r.phone.AddChat(chat("g1", 2)) // unpinned in Google Messages
			r.phone.Remove("g2")           // no longer listed at all
			ok(t, r.e.refreshInbox(recentChats))
			eq(t, "pins", r.pins(), "g2")
		})
	})
	t.Run("pins made here are not removed by a sync", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, true, with(chat("a", 1), chat("g1", 2, pinned)))
			ok(t, pin(r, "a", true))
			ok(t, r.e.refreshInbox(allChats))
			eq(t, "pins", r.pins(), "g1 a")
		})
	})
	t.Run("unpinning a chat the phone has pinned sticks across syncs and restarts", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, true, with(chat("g1", 2, pinned)))
			ok(t, pin(r, "g1", false))
			ok(t, r.e.refreshInbox(allChats))
			eq(t, "pins", r.pins(), "")
			r.restart(true)
			synctest.Wait()
			eq(t, "pins after a restart", r.pins(), "")
			// Pinning it again here works, and then follows the phone again.
			ok(t, pin(r, "g1", true))
			eq(t, "pins", r.pins(), "g1")
			r.phone.Update("g1", func(c *gm.Conversation) { c.Pinned = false })
			synctest.Wait()
			eq(t, "pins once the phone unpins it", r.pins(), "")
		})
	})
}

// ---- from rename_test.dart ----

func TestRenameGroup(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("g", 1, func(c *gm.Conversation) { c.IsGroup = true; c.Name = "Old" })))
		r.phone.Silent = true // the phone's own update isn't relied on
		_, err := r.e.renameGroup(bg, api.RenameParams{ConvID: "g", Name: "  New name "})
		ok(t, err)
		eq(t, "request", fmt.Sprint(r.phone.Calls("RenameGroup")), "[RenameGroup[g New name]]")
		eq(t, "name", r.chatOf("g").Name, "New name")
		// Blank and unchanged names are ignored.
		for _, name := range []string{"   ", "New name"} {
			_, err := r.e.renameGroup(bg, api.RenameParams{ConvID: "g", Name: name})
			ok(t, err)
		}
		eq(t, "requests", len(r.phone.Calls("RenameGroup")), 1)
		r.restart(false)
		eq(t, "name after a restart", r.chatOf("g").Name, "New name")
	})
}

// ---- the rest of a chat row ----

func TestTypingShowsAndRunsOut(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)))
		r.phone.Push(gm.Event{Kind: gm.EvTyping, Typing: &gm.Typing{ConversationID: "a", Typing: true}})
		r.phone.Push(gm.Event{Kind: gm.EvTyping, Typing: &gm.Typing{ConversationID: "b", Typing: true}})
		synctest.Wait()
		if !r.chatOf("a").Typing || !r.chatOf("b").Typing {
			t.Fatal("typing not shown")
		}
		// Their message ends it.
		r.phone.Receive(gm.Message{ConversationID: "a", Text: "done", Timestamp: time.Now()})
		synctest.Wait()
		if r.chatOf("a").Typing {
			t.Fatal("still typing after their message")
		}
		// The phone doesn't always say when typing stopped.
		r.drain()
		time.Sleep(typingFor + time.Second)
		synctest.Wait()
		if r.chatOf("b").Typing {
			t.Fatal("typing never ran out")
		}
		if scopes, _ := r.drain(); !slices.Contains(scopes, "chats") {
			t.Fatal("the app wasn't told to redraw")
		}
	})
}

func TestThePhonesRCSSettingsAreKept(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		if r.e.Status().Phone != nil {
			t.Fatal("settings before the phone reported any")
		}
		r.phone.Push(gm.Event{Kind: gm.EvSettings, Settings: &gm.Settings{HasRCS: true, SendReadReceipts: true}})
		synctest.Wait()
		got := r.e.Status().Phone
		if got == nil || !got.SendReadReceipts || got.ShowTypingIndicators {
			t.Fatalf("%+v", got)
		}
		r.restart(false)
		if got := r.e.Status().Phone; got == nil || !got.SendReadReceipts {
			t.Fatalf("after a restart: %+v", got)
		}
	})
}

func TestChatRowDetails(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(
			chat("a", 1),
			chat("g", 2, func(c *gm.Conversation) { c.IsGroup = true; c.GroupAvatarURL = "https://example.invalid/g.jpg" }),
			chat("h", 3, func(c *gm.Conversation) { c.Participants[1].IsVisible = false }),
		))
		a := r.chatOf("a")
		eq(t, "photo of a 1:1 chat", a.PhotoKey, "p-a")
		eq(t, "photo of a group", r.chatOf("g").PhotoKey, "g:g")
		eq(t, "photo when nobody is shown", r.chatOf("h").PhotoKey, "")
		if !r.chatOf("h").Participants[1].Hidden || a.Participants[1].Hidden || !a.Participants[0].IsMe {
			t.Fatalf("participants: %+v", r.chatOf("h").Participants)
		}
		if _, err := r.e.chatList(bg, api.ChatListParams{Folder: "nope"}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("unknown folder: %v", err)
		}
	})
}
