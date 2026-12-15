package gmfake

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/gm"
)

var t0 = time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

// recorder collects what the phone pushes. Pushes can come from the phone's
// own goroutines (a delayed echo), so it is locked.
type recorder struct {
	mu  sync.Mutex
	got []gm.Event
}

func (r *recorder) reset() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.got = nil
}

func (r *recorder) all() []gm.Event {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]gm.Event(nil), r.got...)
}

func connected(t *testing.T) (*Phone, *recorder) {
	t.Helper()
	p := New()
	r := &recorder{}
	p.OnEvent(func(e gm.Event) {
		r.mu.Lock()
		defer r.mu.Unlock()
		r.got = append(r.got, e)
	})
	if err := p.Connect(context.Background()); err != nil {
		t.Fatal(err)
	}
	return p, r
}

func TestHistoryPagesFromNewestToTheStart(t *testing.T) {
	p, _ := connected(t)
	p.AddChat(gm.Conversation{ID: "c"})
	for i := range 7 {
		p.AddMessages(gm.Message{ID: fmt.Sprint("m", i), ConversationID: "c", Timestamp: t0.Add(time.Duration(i) * time.Minute)})
	}
	var ids []string
	var cur *gm.Cursor
	pages := 0
	for {
		page, err := p.FetchMessages(context.Background(), "c", 3, cur)
		if err != nil {
			t.Fatal(err)
		}
		pages++
		for _, m := range page.Messages {
			ids = append(ids, m.ID)
		}
		if cur = page.Next; cur == nil {
			break
		}
	}
	if fmt.Sprint(ids) != "[m6 m5 m4 m3 m2 m1 m0]" || pages != 3 {
		t.Fatalf("got %v in %d pages", ids, pages)
	}
}

func TestChatListFoldersAndPaging(t *testing.T) {
	p, _ := connected(t)
	for i := range 5 {
		p.AddChat(gm.Conversation{ID: fmt.Sprint("c", i), LastMessageAt: t0.Add(time.Duration(i) * time.Hour)})
	}
	p.AddChat(gm.Conversation{ID: "arch", Archived: true, LastMessageAt: t0})
	p.AddChat(gm.Conversation{ID: "spam", Blocked: true, Archived: true, LastMessageAt: t0})
	p.AddChat(gm.Conversation{ID: "gone", Deleted: true, LastMessageAt: t0})
	list := func(f gm.Folder) (ids []string) {
		var cur *gm.Cursor
		for {
			page, err := p.ListConversationsPage(context.Background(), f, 2, cur)
			if err != nil {
				t.Fatal(err)
			}
			for _, c := range page.Conversations {
				ids = append(ids, c.ID)
			}
			if cur = page.Next; cur == nil {
				return ids
			}
		}
	}
	if got := fmt.Sprint(list(gm.FolderInbox)); got != "[c4 c3 c2 c1 c0]" {
		t.Errorf("inbox: %s", got)
	}
	if got := fmt.Sprint(list(gm.FolderArchive)); got != "[arch]" {
		t.Errorf("archive: %s", got)
	}
	if got := fmt.Sprint(list(gm.FolderSpam)); got != "[spam]" {
		t.Errorf("spam: %s", got)
	}
}

func TestSendIsEchoedLaterWithTheSameTmpID(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, got := connected(t)
		p.AddChat(gm.Conversation{ID: "c"})
		p.EchoDelay = 2 * time.Second
		got.reset()
		if _, err := p.SendText(context.Background(), "c", "hello", gm.SendOptions{TmpID: "tmp-1"}); err != nil {
			t.Fatal(err)
		}
		if len(got.all()) != 0 {
			t.Fatalf("echo arrived before its delay: %v", got.all())
		}
		time.Sleep(3 * time.Second)
		synctest.Wait()
		if len(got.all()) != 2 || got.all()[0].Message.TmpID != "tmp-1" || got.all()[0].Message.Status != gm.StatusSent || got.all()[1].Conversation.Preview != "hello" {
			t.Fatalf("got %+v", got.all())
		}
	})
}

func TestALostEchoIsStillOnThePhone(t *testing.T) {
	p, got := connected(t)
	p.AddChat(gm.Conversation{ID: "c"})
	p.EchoDelay = -1
	got.reset()
	if _, err := p.SendText(context.Background(), "c", "hello", gm.SendOptions{TmpID: "tmp-1"}); err != nil {
		t.Fatal(err)
	}
	if len(got.all()) != 0 {
		t.Fatalf("nothing should be pushed: %v", got.all())
	}
	page, _ := p.FetchMessages(context.Background(), "c", 10, nil)
	if len(page.Messages) != 1 || page.Messages[0].TmpID != "tmp-1" {
		t.Fatalf("the message should be there to fetch: %+v", page.Messages)
	}
}

func TestSuccessThatDoesNothingIsAnError(t *testing.T) {
	p, _ := connected(t)
	p.AddChat(gm.Conversation{ID: "c"})
	p.IgnoreActions = true
	if err := p.SetMuted(context.Background(), "c", true); err == nil || p.Chat("c").Muted {
		t.Fatalf("err=%v muted=%v", err, p.Chat("c").Muted)
	}
	p.IgnoreActions = false
	if err := p.SetMuted(context.Background(), "c", true); err != nil || !p.Chat("c").Muted {
		t.Fatalf("err=%v muted=%v", err, p.Chat("c").Muted)
	}
}

func TestFailuresAndCallLog(t *testing.T) {
	p, _ := connected(t)
	p.AddChat(gm.Conversation{ID: "c"})
	boom := errors.New("phone not responding")
	p.FailNext("SendText", boom)
	if _, err := p.SendText(context.Background(), "c", "x", gm.SendOptions{TmpID: "t"}); !errors.Is(err, boom) {
		t.Fatalf("got %v", err)
	}
	p.EchoFirst = true
	if _, err := p.SendText(context.Background(), "c", "x", gm.SendOptions{TmpID: "t"}); err != nil {
		t.Fatal(err)
	}
	if n := len(p.Calls("SendText")); n != 2 {
		t.Fatalf("%d SendText calls recorded", n)
	}
	p.Disconnect()
	if _, err := p.FetchMessages(context.Background(), "c", 1, nil); err == nil {
		t.Fatal("a request with no connection should fail")
	}
}

func TestASilentPhoneStillAnswers(t *testing.T) {
	p, got := connected(t)
	p.AddChat(gm.Conversation{ID: "c"})
	p.Silent = true
	got.reset()
	p.Receive(gm.Message{ConversationID: "c", Text: "psst", Timestamp: t0})
	if len(got.all()) != 0 {
		t.Fatalf("a silent phone pushed: %v", got.all())
	}
	page, _ := p.FetchMessages(context.Background(), "c", 10, nil)
	if len(page.Messages) != 1 || !p.Chat("c").Unread {
		t.Fatal("the message should be there to fetch, and the chat unread")
	}
}
