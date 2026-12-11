package engine

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// withHistory lets the background download run.
func withHistory(r *rig) { r.history = true }

func (r *rig) stored2(convID string) int {
	n := 0
	rows, err := r.e.db.Messages(bg, convID, 0, "", 100000)
	if err == nil {
		n = len(rows)
	}
	return n
}

func (r *rig) historyDone(convID string) bool {
	done, err := r.e.db.HistoryDone(bg, convID)
	ok(r.t, err)
	return done
}

// finish waits for the download to stop running.
func (r *rig) finish() api.HistoryProgress {
	r.t.Helper()
	for range 2000 {
		time.Sleep(time.Second)
		synctest.Wait()
		r.e.mu.Lock()
		running := r.e.hist.running
		r.e.mu.Unlock()
		if !running {
			return r.e.Status().History
		}
	}
	r.t.Fatal("the history download never finished")
	return api.HistoryProgress{}
}

func pagesFetched(r *rig) int { return len(r.phone.Calls("FetchMessages")) }

// From search_backfill_test.dart.
func TestHistoryDownloadsEverythingResumesAndCatchesUpTheHead(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, withHistory, with(chat("big", 5), chat("small", 50), chat("arch", 500, archived)), func(r *rig) {
			history(r, "big", "b", 430, 5)
			history(r, "small", "s", 30, 50)
			history(r, "arch", "a", 10, 500)
		})
		// Interrupted partway through the deep pass (switched off in Settings).
		for r.stored2("big") < 250 {
			time.Sleep(100 * time.Millisecond)
			synctest.Wait()
		}
		s, _ := r.e.getSettings(bg, api.None{})
		s.DownloadHistory = false
		_, err := r.e.setSettings(bg, s)
		ok(t, err)
		p := r.finish()
		eq(t, "phase when switched off", p.Phase, api.HistoryPaused)
		if r.historyDone("big") || !r.historyDone("small") || !r.historyDone("arch") {
			t.Fatalf("done: big %v small %v arch %v", r.historyDone("big"), r.historyDone("small"), r.historyDone("arch"))
		}
		// The shallow pass came first: every chat had its newest pages
		// before any was finished.
		eq(t, "archived chats are included", r.stored2("arch"), 10)

		// Switched on again: it continues where it stopped, without
		// fetching what it has.
		r.phone.ResetCalls()
		s.DownloadHistory = true
		_, err = r.e.setSettings(bg, s)
		ok(t, err)
		p = r.finish()
		if !r.historyDone("big") || r.stored2("big") != 430 {
			t.Fatalf("big: done %v, stored %d", r.historyDone("big"), r.stored2("big"))
		}
		if n := pagesFetched(r); n > 5 {
			t.Fatalf("%d pages fetched to finish 180 messages", n)
		}
		if p.Phase != api.HistoryIdle || p.ChatsDone != 3 || p.ChatsTotal != 3 || p.MessagesStored != 470 || p.LastCompleted == nil {
			t.Fatalf("%+v", p)
		}
		// Everything downloaded is searchable, and a chat that is complete
		// knows where it starts.
		res, err := r.e.search(bg, api.SearchParams{Query: "b1", Limit: 1000})
		ok(t, err)
		eq(t, "the oldest message is found", res.Messages[len(res.Messages)-1].Message.ID, "b1")
		w := r.window(api.ThreadWindowParams{ConvID: "big", Before: "b2"})
		if msgIDs(w.Messages) != "b1" || !w.ReachedStart {
			t.Fatalf("%+v", w)
		}

		// New messages arrive while kMessage is closed: more than one page.
		r.e.Shutdown()
		time.Sleep(3 * time.Hour)
		for i := 31; i <= 100; i++ {
			r.phone.AddMessages(gm.Message{ID: "late" + strings.Repeat("0", 3-len(itoa(i))) + itoa(i), ConversationID: "small",
				Text: "late news", Timestamp: time.Now().Add(time.Duration(i-200) * time.Minute)})
		}
		r.phone.ResetCalls()
		r.q = api.NewQueue()
		r.open(true)
		r.finish()
		eq(t, "stored", r.stored2("small"), 100)
		res, err = r.e.search(bg, api.SearchParams{Query: "late news", Limit: 500})
		ok(t, err)
		eq(t, "searchable", len(res.Messages), 70)
		var deep int
		for _, c := range r.phone.Calls("FetchMessages") {
			if c.Args[0] == "small" && c.Args[1] == historyPage {
				deep++
			}
		}
		eq(t, "only the new pages at the top are fetched", deep, 2)
		// Nothing new: another run fetches no history at all.
		r.restart(true)
		r.phone.ResetCalls()
		r.finish()
		for _, c := range r.phone.Calls("FetchMessages") {
			if c.Args[1] == historyPage {
				t.Fatalf("a run with nothing new fetched %v", c)
			}
		}
		// What it did is in the log, as counts only.
		log, _ := os.ReadFile(filepath.Join(r.dir, "backfill.log"))
		if !strings.Contains(string(log), "run end: pages=") || strings.Contains(string(log), "late news") {
			t.Fatalf("log:\n%s", log)
		}
	})
}

func itoa(i int) string {
	s := ""
	for ; i > 0; i /= 10 {
		s = string(rune('0'+i%10)) + s
	}
	return s
}

func TestASpuriousEmptyPageIsCheckedAgainBeforeAChatIsCalledDone(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)), func(r *rig) { history(r, "c", "m", 150, 5) })
		r.phone.EmptyPages = 1 // the next older page blips empty
		r.history = true
		r.restart(true)
		r.finish()
		eq(t, "stored", r.stored2("c"), 150)
		if !r.historyDone("c") {
			t.Fatal("not done")
		}
	})
}

func TestAChatTimeNewerThanItsLastMessageDoesNotRefetchEveryRun(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, withHistory, with(chat("c", 20)), func(r *rig) { history(r, "c", "m", 10, 20) })
		r.finish()
		// A reaction moved the chat's time past its newest message.
		r.phone.AddChat(chat("c", 5))
		for range 3 {
			r.restart(true)
			r.phone.ResetCalls()
			r.finish()
		}
		for _, c := range r.phone.Calls("FetchMessages") {
			if c.Args[1] == historyPage {
				t.Fatalf("fetched again: %v", c)
			}
		}
	})
}

func TestTogglingOffThenOnWhileARunIsStoppingStartsANewRun(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, withHistory, with(chat("c", 5)), func(r *rig) { history(r, "c", "m", 400, 5); r.phone.FetchDelay = time.Second })
		time.Sleep(3 * time.Second)
		synctest.Wait()
		s, _ := r.e.getSettings(bg, api.None{})
		s.DownloadHistory = false
		_, err := r.e.setSettings(bg, s)
		ok(t, err)
		s.DownloadHistory = true // switched back on before the run noticed
		_, err = r.e.setSettings(bg, s)
		ok(t, err)
		r.finish()
		r.finish()
		if !r.historyDone("c") || r.stored2("c") != 400 {
			t.Fatalf("done %v, stored %d", r.historyDone("c"), r.stored2("c"))
		}
	})
}

func TestHistoryWaitsWhileDisconnectedAndRetriesFailuresQuietly(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, withHistory, with(chat("c", 5)), func(r *rig) { history(r, "c", "m", 120, 5); r.phone.FetchDelay = time.Second })
		time.Sleep(1500 * time.Millisecond)
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.drain()
		before := pagesFetched(r)
		time.Sleep(10 * time.Minute)
		synctest.Wait()
		if got := pagesFetched(r); got > before+1 {
			t.Fatalf("%d pages requested while disconnected", got-before)
		}
		r.phone.FailNext("FetchMessages", errors.New("phone not responding"), errors.New("phone not responding"))
		r.phone.SetState(gm.StateConnected, "")
		r.finish()
		if !r.historyDone("c") || r.stored2("c") != 120 {
			t.Fatalf("done %v, stored %d", r.historyDone("c"), r.stored2("c"))
		}
		if _, effects := r.drain(); len(effects) != 0 {
			t.Fatalf("the user was bothered: %+v", effects)
		}
	})
}

// On a phone, history downloads only when the device says it may (on Wi-Fi
// and charging), and the reason for waiting is shown.
func TestOnAPhoneHistoryWaitsForTheDevicesConditions(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, false, withHistory, with(chat("c", 5)), func(r *rig) { history(r, "c", "m", 600, 5); r.phone.FetchDelay = time.Second })
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "downloaded before being allowed", r.stored2("c"), 0)
		_, err := r.e.setConditions(bg, api.ConditionsParams{Reason: "Waiting for Wi-Fi"})
		ok(t, err)
		eq(t, "why", r.e.Status().History.WaitingFor, "Waiting for Wi-Fi")
		_, err = r.e.setConditions(bg, api.ConditionsParams{HistoryAllowed: true})
		ok(t, err)
		time.Sleep(4 * time.Second)
		synctest.Wait()
		if r.stored2("c") == 0 || r.e.Status().History.WaitingFor != "" {
			t.Fatalf("not started: %+v", r.e.Status().History)
		}
		// Unplugged partway: it stops, and continues when allowed again.
		_, err = r.e.setConditions(bg, api.ConditionsParams{Reason: "Waiting for a charger"})
		ok(t, err)
		p := r.finish()
		if p.Phase != api.HistoryPaused || r.historyDone("c") {
			t.Fatalf("%+v, done %v", p, r.historyDone("c"))
		}
		_, err = r.e.setConditions(bg, api.ConditionsParams{HistoryAllowed: true})
		ok(t, err)
		r.finish()
		eq(t, "stored", r.stored2("c"), 600)
	})
}

// Things the user is waiting for go before the history download.
func TestHistoryYieldsToAnOpenedChat(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, withHistory, with(chat("big", 5), chat("c", 6)), func(r *rig) {
			history(r, "big", "b", 2000, 5)
			history(r, "c", "m", 3, 6)
			r.phone.FetchDelay = 500 * time.Millisecond
		})
		time.Sleep(5 * time.Second)
		synctest.Wait()
		began := time.Now()
		r.show("c", true)
		for len(r.window(api.ThreadWindowParams{ConvID: "c"}).Messages) < 3 {
			time.Sleep(50 * time.Millisecond)
			synctest.Wait()
			if time.Since(began) > 5*time.Second {
				t.Fatal("an opened chat waited behind the history download")
			}
		}
	})
}
