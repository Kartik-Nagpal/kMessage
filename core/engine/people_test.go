package engine

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

func names(cs []api.Contact) string {
	var out []string
	for _, c := range cs {
		out = append(out, c.Name)
	}
	return strings.Join(out, ", ")
}

// From compose_test.dart.
func TestContactsMergeChatsAndThePhonesContacts(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(
			chat("a", 1, func(c *gm.Conversation) {
				c.Participants[1].FullName, c.Participants[1].Number = "Ada Lovelace", "+1 (555) 123-4567"
			}),
			chat("b", 2, func(c *gm.Conversation) { c.Participants[1].FullName, c.Participants[1].Number = "", "+15550000002" }),
			chat("s", 3, func(c *gm.Conversation) { c.Blocked = true; c.Participants[1].FullName = "Spammer" }),
		), func(r *rig) {
			r.phone.Contacts = []gm.Contact{
				{Name: "Ada (work)", Number: "5551234567"}, // the same person as in chat a
				{Name: "Grace Hopper", Number: "+15559998888"},
				{Name: "No number"},
			}
			r.phone.TopContacts = []gm.Contact{{Name: "Grace Hopper", Number: "+15559998888"}}
		})
		synctest.Wait()
		get := func(q string) string {
			res, err := r.e.contacts(bg, api.ContactsParams{Query: q})
			ok(t, err)
			return names(res.Contacts)
		}
		eq(t, "before typing: the frequent ones", get(""), "Grace Hopper")
		eq(t, "by name", get("ada"), "Ada Lovelace")
		eq(t, "by digits, however the number is written", get("555-123"), "Ada Lovelace")
		eq(t, "a person without a name shows by number", get("0000002"), "+15550000002")
		eq(t, "phone contacts", get("grace"), "Grace Hopper")
		eq(t, "blocked chats aren't offered", get("spam"), "")
		eq(t, "two digits don't match numbers", get("99"), "")
		// Read once a day, not on every look.
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("ListContacts")), 1)
		time.Sleep(25 * time.Hour)
		get("")
		synctest.Wait()
		eq(t, "requests a day later", len(r.phone.Calls("ListContacts")), 2)
		// Kept for the next start.
		r.restart(false)
		eq(t, "after a restart", get("grace"), "Grace Hopper")
	})
}

func TestStartingAChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1, func(c *gm.Conversation) { c.Participants = c.Participants[1:]; c.Participants[0].Number = "+15550001" })))
		res, err := r.e.startChat(bg, api.StartChatParams{Numbers: []string{"+15550001"}})
		ok(t, err)
		eq(t, "an existing chat is found", res.Chat.ID, "a")
		res, err = r.e.startChat(bg, api.StartChatParams{Numbers: []string{"+15550002", "+15550003"}, GroupName: "Trip"})
		ok(t, err)
		if !res.Chat.IsGroup || res.Chat.Name != "Trip" || len(res.Chat.Participants) != 2 {
			t.Fatalf("%+v", res.Chat)
		}
		eq(t, "it is in the inbox", strings.Contains(r.inbox(), res.Chat.ID), true)
		// And can be sent to at once.
		r.send(res.Chat.ID, "hello all")
		eq(t, "sent", r.stored(res.Chat.ID), "hello all=sent")
		if _, err := r.e.startChat(bg, api.StartChatParams{}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("nobody: %v", err)
		}
		r.phone.FailNext("GetOrCreateConversation", errors.New("not on RCS"))
		if _, err := r.e.startChat(bg, api.StartChatParams{Numbers: []string{"+15550009"}}); api.CodeOf(err) != api.ErrRefused {
			t.Fatalf("refused: %v", err)
		}
	})
}

// From avatars_test.dart.
func TestPicturesAreFetchedInBatchesKeptAndRefreshedAtMostDaily(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("g", 1, func(c *gm.Conversation) { c.IsGroup = true; c.GroupAvatarURL = "https://example.invalid/g" })))
		r.phone.Thumbs["p1"], r.phone.Thumbs["https://example.invalid/g"] = []byte("one"), []byte("group")
		r.drain()
		ask := func(key string) string {
			res, err := r.e.avatarFile(bg, api.AvatarParams{PhotoKey: key})
			ok(t, err)
			return res.Path
		}
		// One screen asks for many: a single request for all the people.
		for i := range 120 {
			eq(t, "before it is fetched", ask(fmt.Sprint("p", i)), "")
		}
		ask("g:g")
		ask("")
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "requests (batches of 50)", len(r.phone.Calls("Thumbnails")), 3)
		eq(t, "group picture requests", len(r.phone.Calls("GroupAvatar")), 1)
		data, _ := os.ReadFile(ask("p1"))
		eq(t, "kept", string(data), "one")
		data, _ = os.ReadFile(ask("g:g"))
		eq(t, "group picture", string(data), "group")
		eq(t, "someone without a picture", ask("p2"), "")
		scopes, _ := r.drain()
		eq(t, "the app is told which changed", strings.Join(scopes, " "), "avatar:g:g avatar:p1")
		// Asked again the same day: no request, also after a restart.
		r.restart(true)
		synctest.Wait()
		r.phone.ResetCalls()
		ask("p1")
		ask("p2")
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "requests the same day", len(r.phone.Calls("Thumbnails")), 0)
		// A day later it is checked again; a removed photo deletes the file.
		time.Sleep(25 * time.Hour)
		delete(r.phone.Thumbs, "p1")
		path := ask("p1")
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "requests a day later", len(r.phone.Calls("Thumbnails")), 1)
		if exists(path) || ask("p1") != "" {
			t.Fatal("a removed photo is still shown")
		}
	})
}

func TestPicturesWaitWhileDisconnectedAndBackOffAfterAFailure(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		r.phone.Thumbs["p1"] = []byte("one")
		ask := func(key string) string {
			res, err := r.e.avatarFile(bg, api.AvatarParams{PhotoKey: key})
			ok(t, err)
			return res.Path
		}
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		ask("p1")
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "requests while disconnected", len(r.phone.Calls("Thumbnails")), 0)
		// Resumes when the connection returns; a failure is retried later.
		r.phone.FailNext("Thumbnails", errors.New("the phone didn't answer"))
		r.phone.SetState(gm.StateConnected, "")
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "requests after reconnecting", len(r.phone.Calls("Thumbnails")), 1)
		eq(t, "nothing yet", ask("p1"), "")
		time.Sleep(avatarBackoff)
		synctest.Wait()
		eq(t, "requests after the pause", len(r.phone.Calls("Thumbnails")), 2)
		if ask("p1") == "" {
			t.Fatal("not fetched after the pause")
		}
	})
}

// From search_backfill_test.dart (app search) plus search inside one chat.
func TestSearch(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(
			chat("a", 1, func(c *gm.Conversation) { c.Name = "Ada Lovelace"; c.Participants[1].Number = "+15551234567" }),
			chat("b", 2, func(c *gm.Conversation) { c.Name = "Book club" }),
			chat("gone", 3, func(c *gm.Conversation) { c.Name = "Ada (old number)" }),
		), func(r *rig) {
			r.phone.AddMessages(
				gm.Message{ID: "a1", ConversationID: "a", Text: "the Analytical Engine weaves algebraic patterns", Timestamp: time.Now().Add(-3 * time.Hour)},
				gm.Message{ID: "a2", ConversationID: "a", Text: "lunch?", Timestamp: time.Now().Add(-2 * time.Hour)},
				gm.Message{ID: "b1", ConversationID: "b", Text: "next book: The Difference Engine", Timestamp: time.Now().Add(-time.Hour)},
				gm.Message{ID: "g1", ConversationID: "gone", Text: "an engine of another kind", Timestamp: time.Now().Add(-4 * time.Hour)},
			)
		})
		for _, id := range []string{"a", "b", "gone"} {
			ok(t, r.e.fetchLatest(id, latestCount, false))
		}
		_, err := r.e.deleteChat(bg, api.ConvParams{ConvID: "gone"})
		ok(t, err)
		synctest.Wait()
		find := func(q, convID string) (chats, hits string) {
			res, err := r.e.search(bg, api.SearchParams{Query: q, ConvID: convID})
			ok(t, err)
			return ids(res.Chats), msgIDs(func() []api.Message {
				var out []api.Message
				for _, h := range res.Messages {
					out = append(out, h.Message)
				}
				return out
			}())
		}
		chats, hits := find("engine", "")
		eq(t, "messages, newest first, deleted chats left out", hits, "b1 a1")
		eq(t, "chats", chats, "")
		chats, hits = find("ada", "")
		eq(t, "chats by name", chats+"/"+hits, "a/")
		chats, _ = find("1234", "")
		eq(t, "chats by number", chats, "a")
		_, hits = find("eng", "")
		eq(t, "a word's beginning is enough", hits, "b1 a1")
		_, hits = find("e", "")
		eq(t, "one character waits for a second", hits, "")
		// Inside one chat (new): only its messages, and no chat matches.
		chats, hits = find("engine", "a")
		eq(t, "inside one chat", chats+"/"+hits, "/a1")
		res, err := r.e.search(bg, api.SearchParams{Query: "analytical"})
		ok(t, err)
		eq(t, "snippet marks the match", strings.Contains(res.Messages[0].Snippet, "\x01Analytical\x02"), true)
		eq(t, "sender", res.Messages[0].Message.SenderName, "")
		// Hostile input doesn't break the query.
		for _, q := range []string{`"`, `a" OR "b`, `NEAR(`, `-engine`, `col:x`, `*`, `((`} {
			if _, err := r.e.search(bg, api.SearchParams{Query: q}); err != nil {
				t.Fatalf("%q: %v", q, err)
			}
		}
		// Opening a hit: the messages around it.
		w := r.window(api.ThreadWindowParams{Around: "a1"})
		eq(t, "around the hit", msgIDs(w.Messages), "a2 a1")
	})
}

func TestWhatWasSharedInAChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 1)), func(r *rig) {
			at := func(min int) time.Time { return time.Now().Add(-time.Duration(min) * time.Minute) }
			r.phone.AddMessages(
				gm.Message{ID: "m1", ConversationID: "c", Timestamp: at(9), Media: []gm.Media{{ID: "p1", MimeType: "image/jpeg"}, {ID: "d1", MimeType: "application/pdf", Name: "menu.pdf"}}},
				gm.Message{ID: "m2", ConversationID: "c", Timestamp: at(8), Media: []gm.Media{{ID: "v1", MimeType: "video/mp4"}}},
				gm.Message{ID: "m3", ConversationID: "c", Timestamp: at(7), Text: "see https://example.com/menu and tell me"},
				gm.Message{ID: "m4", ConversationID: "c", Timestamp: at(6), Text: "mail me at ada@example.com"},
				gm.Message{ID: "m5", ConversationID: "c", Timestamp: at(5), Text: "no link here. Really"},
				gm.Message{ID: "m6", ConversationID: "c", Timestamp: at(4), Text: "example.org was removed", Status: gm.StatusDeleted},
			)
		})
		ok(t, r.e.fetchLatest("c", latestCount, false))
		list := func(kind string) string {
			res, err := r.e.sharedItems(bg, api.SharedItemsParams{ConvID: "c", Kind: kind})
			ok(t, err)
			var out []string
			for _, it := range res.Items {
				out = append(out, fmt.Sprint(it.Message.ID, ":", it.Attachment))
			}
			return strings.Join(out, " ")
		}
		eq(t, "photos and videos, newest first", list("media"), "m2:0 m1:0")
		eq(t, "files", list("files"), "m1:1")
		eq(t, "messages that may hold a link", list("links"), "m4:-1 m3:-1")
		if _, err := r.e.sharedItems(bg, api.SharedItemsParams{ConvID: "c", Kind: "nope"}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("got %v", err)
		}
	})
}
