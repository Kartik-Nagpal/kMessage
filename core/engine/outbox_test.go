package engine

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// ---- helpers ----

func (r *rig) send(convID, text string) {
	r.t.Helper()
	if _, err := r.e.sendText(bg, api.SendTextParams{ConvID: convID, Text: text}); err != nil {
		r.t.Fatal(err)
	}
	synctest.Wait()
}

// schedule puts text in the composer and schedules it.
func (r *rig) schedule(convID, text string, in time.Duration) {
	r.t.Helper()
	at := time.Now().Add(in)
	_, err := r.e.setDraft(bg, api.SetDraftParams{ConvID: convID, Text: text})
	ok(r.t, err)
	_, err = r.e.sendDraft(bg, api.SendDraftParams{ConvID: convID, SendAt: &at})
	ok(r.t, err)
	synctest.Wait()
}

func describe(msgs []api.Message) string {
	var out []string
	for _, m := range msgs {
		what := m.Text
		if len(m.Attachments) > 0 {
			what = "[" + m.Attachments[0].Name + "]" + what
		}
		out = append(out, fmt.Sprint(what, "=", m.Status))
	}
	return strings.Join(out, " ")
}

// pending is a chat's waiting list: "text=status …", oldest first.
func (r *rig) pending(convID string) string {
	return describe(r.window(api.ThreadWindowParams{ConvID: convID}).Pending)
}

func (r *rig) scheduled(convID string) string {
	return describe(r.window(api.ThreadWindowParams{ConvID: convID}).Scheduled)
}

// stored is what the phone's copies in a chat look like here, newest first.
func (r *rig) stored(convID string) string {
	return describe(r.window(api.ThreadWindowParams{ConvID: convID}).Messages)
}

func sends(r *rig) string {
	var out []string
	for _, c := range r.phone.Calls() {
		if c.Method == "SendText" || c.Method == "SendFile" {
			out = append(out, fmt.Sprint(c.Args[1]))
		}
	}
	return strings.Join(out, " | ")
}

func (r *rig) first(convID string) api.Message {
	r.t.Helper()
	w := r.window(api.ThreadWindowParams{ConvID: convID})
	if len(w.Pending) == 0 {
		r.t.Fatal("nothing waiting")
	}
	return w.Pending[0]
}

func tmpFile(t *testing.T, name, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), name)
	ok(t, os.WriteFile(path, []byte(content), 0o600))
	return path
}

var uuid = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

// ---- from send_status_test.dart ----

func TestASentMessageShowsAtOnceAndBecomesThePhonesCopy(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.EchoDelay = 2 * time.Second
		r.phone.ResetCalls()
		r.drain()
		r.send("c", "  hi  ")
		eq(t, "waiting", r.pending("c"), "hi=sending")
		eq(t, "phone's copies", r.stored("c"), "")
		bubble := r.first("c")
		if !uuid.MatchString(bubble.Key) || !bubble.Local || !bubble.FromMe || bubble.ID != bubble.Key {
			t.Fatalf("%+v", bubble)
		}
		if scopes, _ := r.drain(); !strings.Contains(strings.Join(scopes, " "), "thread:c") {
			t.Fatalf("dirty: %v", scopes)
		}
		// The engine picked the id the phone will echo.
		eq(t, "id sent with the request", fmt.Sprint(r.phone.Calls("SendText")[0].Args[2]), bubble.Key)
		time.Sleep(3 * time.Second)
		synctest.Wait()
		eq(t, "waiting", r.pending("c"), "")
		eq(t, "phone's copies", r.stored("c"), "hi=sent")
		real := r.window(api.ThreadWindowParams{ConvID: "c"}).Messages[0]
		if real.Key != bubble.Key || real.Local || real.ID == bubble.ID {
			t.Fatalf("the bubble didn't keep its identity: %+v", real)
		}
		eq(t, "requests", sends(r), "hi")
		// Empty text sends nothing.
		r.send("c", "   ")
		eq(t, "requests", sends(r), "hi")
	})
}

func TestAnEchoThatBeatsTheSendCallLeavesOneBubble(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.EchoFirst, r.phone.AcceptDelay = true, 3*time.Second
		r.send("c", "hi")
		eq(t, "while the call is still out", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
		time.Sleep(5 * time.Second)
		synctest.Wait()
		eq(t, "after it returned", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
	})
}

func TestASendConfirmedRightAwayIsNotAskedAbout(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.ResetCalls()
		r.send("c", "hi")
		time.Sleep(5 * time.Minute)
		synctest.Wait()
		eq(t, "fetches", fetches(r), "")
		eq(t, "phone's copies", r.stored("c"), "hi=sent")
	})
}

// The phone's update after a send is pushed, and the push can be minutes
// late or never come. A request is always answered, so the engine asks.
func TestASendWhoseUpdateNeverArrivesIsConfirmedByAsking(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.EchoDelay = -1 // the phone has it; nothing is pushed
		r.phone.ResetCalls()
		r.send("c", "hi")
		eq(t, "waiting", r.pending("c"), "hi=sending")
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "too soon to ask", fetches(r), "")
		time.Sleep(1500 * time.Millisecond)
		synctest.Wait()
		eq(t, "asked", fetches(r), "c/20/")
		eq(t, "waiting", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
		// Nothing left waiting: no more asking.
		time.Sleep(5 * time.Minute)
		synctest.Wait()
		eq(t, "asked", fetches(r), "c/20/")
	})
}

func TestAMessageThePhoneStillCallsSendingKeepsBeingAskedAbout(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.EchoDelay = -1
		r.send("c", "hi")
		// On the phone it sits at "sending" (no signal there, say).
		onPhone := r.phone.Messages("c")[0]
		onPhone.Status = gm.StatusSending
		r.phone.AddMessages(onPhone)
		r.phone.ResetCalls()
		time.Sleep(21 * time.Second)
		synctest.Wait()
		eq(t, "asked at 2, 5, 10 and 20 s", len(r.phone.Calls("FetchMessages")), 4)
		// The phone's copy is stored as it is, not treated as a placeholder.
		eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "/hi=sending")
		time.Sleep(2 * time.Minute)
		synctest.Wait()
		if n := len(r.phone.Calls("FetchMessages")); n < 7 || n > 9 {
			t.Fatalf("asked %d times in two more minutes, want one per 30 s", n)
		}
		onPhone.Status = gm.StatusDelivered
		r.phone.AddMessages(onPhone)
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "shown", r.stored("c"), "hi=delivered")
		r.phone.ResetCalls()
		time.Sleep(5 * time.Minute)
		synctest.Wait()
		eq(t, "asked once it is delivered", fetches(r), "")
	})
}

func TestAMessageThePhoneAcceptedAndNeverShowsBecomesNotDelivered(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SendVanishes = true
		r.send("c", "hi")
		time.Sleep(confirmWithin - time.Minute)
		synctest.Wait()
		eq(t, "still waiting", r.pending("c"), "hi=sending")
		time.Sleep(2 * time.Minute)
		synctest.Wait()
		eq(t, "given up", r.pending("c"), "hi=failed")
		eq(t, "why", r.first("c").Error, errUnconfirmed)
		r.phone.ResetCalls()
		time.Sleep(10 * time.Minute)
		synctest.Wait()
		eq(t, "requests afterwards", len(r.phone.Calls()), 0)
	})
}

func TestAFailedSendStaysSurvivesARestartAndCanBeTriedAgain(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.drain()
		r.phone.FailNext("SendText", errors.New("the phone said no"))
		r.send("c", "hi")
		eq(t, "waiting", r.pending("c"), "hi=failed")
		failed := r.first("c")
		eq(t, "why", failed.Error, "the phone said no")
		_, effects := r.drain()
		if len(effects) != 1 || effects[0].Type != api.EffectError || effects[0].Text != "the phone said no" {
			t.Fatalf("effects: %+v", effects)
		}
		r.restart(true)
		synctest.Wait()
		eq(t, "after a restart", r.pending("c"), "hi=failed")
		eq(t, "sent by itself after the restart", sends(r), "hi")

		// Try Again sends it as a new message.
		_, err := r.e.retrySend(bg, api.MessageParams{MessageID: failed.ID})
		ok(t, err)
		synctest.Wait()
		eq(t, "after Try Again", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
		calls := r.phone.Calls("SendText")
		if len(calls) != 2 || calls[0].Args[2] == calls[1].Args[2] {
			t.Fatalf("Try Again must be a new message: %v", calls)
		}
		if _, err := r.e.retrySend(bg, api.MessageParams{MessageID: failed.ID}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("trying the same one again: %v", err)
		}
	})
}

func TestARequestThePhoneNeverAnsweredIsReportedInPlainWords(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SendHangs, r.phone.SendLost = true, true
		r.send("c", "hi")
		eq(t, "while waiting for the phone", r.pending("c"), "hi=sending")
		time.Sleep(61 * time.Second)
		synctest.Wait()
		eq(t, "why", r.first("c").Error, errNoAnswer)
	})
}

func TestALateEchoReplacesAFailedBubble(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SendHangs = true // it went through, but the answer never came
		r.send("c", "hi")
		time.Sleep(61 * time.Second)
		synctest.Wait()
		// The engine asked after the timeout? No: a failed send isn't watched.
		// The phone's update arrives later by itself.
		if got := r.pending("c") + "/" + r.stored("c"); got != "hi=failed/" && got != "/hi=sent" {
			t.Fatalf("after the timeout: %s", got)
		}
		echo := r.phone.Messages("c")[0]
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &echo})
		synctest.Wait()
		eq(t, "after the late echo", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
	})
}

func TestDeleteDropsAFailedMessageForGood(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.FailNext("SendText", errors.New("no"))
		r.send("c", "hi")
		_, err := r.e.discardSend(bg, api.MessageParams{MessageID: r.first("c").ID})
		ok(t, err)
		eq(t, "waiting", r.pending("c"), "")
		r.restart(true)
		synctest.Wait()
		eq(t, "after a restart", r.pending("c")+"/"+r.stored("c"), "/")
	})
}

func TestSendingWhileAnotherDeviceHasThePhonesAttentionTakesItFirst(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		r.send("c", "hi")
		time.Sleep(time.Second)
		synctest.Wait()
		if r.calls("Reactivate") != 1 {
			t.Fatalf("reactivates %d", r.calls("Reactivate"))
		}
		eq(t, "sent", r.pending("c")+"/"+r.stored("c"), "/hi=sent")

		// When the phone won't give it: Not Delivered, with the reason.
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		r.drain()
		r.phone.FailNext("Reactivate", errors.New("timeout"))
		r.send("c", "again")
		time.Sleep(slotWait + time.Second)
		synctest.Wait()
		eq(t, "waiting", r.pending("c"), "again=failed")
		eq(t, "why", r.first("c").Error, errOtherDevice)
		if _, effects := r.drain(); len(effects) != 1 || effects[0].Text != errOtherDevice {
			t.Fatalf("effects: %+v", effects)
		}
	})
}

// ---- order, files, replies ----

func TestADraftGoesOutInOrderFilesThenText(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		a, b := tmpFile(t, "a.jpg", "aaa"), tmpFile(t, "b.pdf", "bbbb")
		ok(t, r.e.db.SetDraftFiles(bg, "c", []string{a, b}))
		_, err := r.e.setDraft(bg, api.SetDraftParams{ConvID: "c", Text: " look at these ", ReplyToID: "m7"})
		ok(t, err)
		if p := r.chatOf("c").DraftPreview; p != "look at these" {
			t.Fatalf("draft preview %q", p)
		}
		r.phone.AcceptDelay, r.phone.EchoDelay = 2*time.Second, time.Second
		r.phone.ResetCalls()
		_, err = r.e.sendDraft(bg, api.SendDraftParams{ConvID: "c"})
		ok(t, err)
		synctest.Wait()
		// One at a time: the second waits for the first to be accepted.
		eq(t, "waiting", r.pending("c"), "[a.jpg]=sending [b.pdf]=queued look at these=queued")
		eq(t, "requests so far", len(r.phone.Calls("SendFile")), 1)
		first := r.first("c")
		if first.Attachments[0].LocalPath != a || first.Attachments[0].MimeType != "image/jpeg" || first.Attachments[0].Size != 3 || first.ReplyToID != "m7" {
			t.Fatalf("%+v", first)
		}
		// The draft is gone the moment it is queued.
		dr, err := r.e.draft(bg, api.ConvParams{ConvID: "c"})
		ok(t, err)
		if dr.Text != "" || len(dr.Attachments) != 0 || dr.ReplyToID != "" || r.chatOf("c").DraftPreview != "" {
			t.Fatalf("draft left behind: %+v", dr)
		}
		time.Sleep(20 * time.Second)
		synctest.Wait()
		var got []string
		for _, c := range r.phone.Calls() {
			if c.Method == "SendFile" || c.Method == "SendText" {
				got = append(got, fmt.Sprint(c.Method, ":", c.Args[1], ":", c.Args[3]))
			}
		}
		eq(t, "requests (the reply goes with the first)", strings.Join(got, " "), "SendFile::m7 SendFile:: SendText:look at these:")
		eq(t, "waiting", r.pending("c"), "")
		// The echo of a sent file keeps pointing at the file it was sent from.
		w := r.window(api.ThreadWindowParams{ConvID: "c"})
		eq(t, "messages", len(w.Messages), 3)
		eq(t, "local file of the first", w.Messages[2].Attachments[0].LocalPath, a)
		r.restart(false)
		eq(t, "local file after a restart", r.window(api.ThreadWindowParams{ConvID: "c"}).Messages[2].Attachments[0].LocalPath, a)
	})
}

func TestAFileThatIsGoneFailsInsteadOfSending(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		path := tmpFile(t, "a.jpg", "aaa")
		ok(t, r.e.db.SetDraftFiles(bg, "c", []string{path}))
		r.phone.FailNext("SendFile", errors.New("upload failed"))
		_, err := r.e.sendDraft(bg, api.SendDraftParams{ConvID: "c"})
		ok(t, err)
		synctest.Wait()
		eq(t, "waiting", r.pending("c"), "[a.jpg]=failed")
		// A failed file keeps its path for Try Again; without the file there
		// is nothing to try.
		ok(t, os.Remove(path))
		_, err = r.e.retrySend(bg, api.MessageParams{MessageID: r.first("c").ID})
		if api.CodeOf(err) != api.ErrNotFound || !strings.Contains(err.Error(), "no longer available") {
			t.Fatalf("got %v", err)
		}
		eq(t, "still there", r.pending("c"), "[a.jpg]=failed")
	})
}

func TestAnEchoWithoutItsIdMatchesTheOldestMessageOfTheSameKind(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		// An old "ok" of mine is on the phone, not yet seen here.
		r.phone.AddMessages(gm.Message{ID: "old", ConversationID: "c", FromMe: true, Text: "ok", Status: gm.StatusSent, Timestamp: time.Now().Add(-time.Hour)})
		r.phone.NoTmpID, r.phone.EchoDelay = true, 30*time.Second
		r.send("c", "ok")
		first := r.first("c")
		time.Sleep(3 * time.Second) // the first follow-up fetches the chat, old "ok" included
		synctest.Wait()
		eq(t, "an old message with the same text confirms nothing", r.pending("c"), "ok=sending")
		time.Sleep(30 * time.Second)
		synctest.Wait()
		eq(t, "waiting", r.pending("c"), "")
		w := r.window(api.ThreadWindowParams{ConvID: "c"})
		eq(t, "phone's copies", describe(w.Messages), "ok=sent ok=sent")
		eq(t, "the bubble keeps its identity", w.Messages[0].Key, first.Key)
	})
}

// ---- the offline queue ----

func TestAMessageSentOfflineGoesOutWhenTheConnectionIsBack(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.phone.ResetCalls()
		r.send("c", "one")
		r.send("c", "two")
		eq(t, "waiting", r.pending("c"), "one=queued two=queued")
		time.Sleep(sendGrace - time.Minute)
		synctest.Wait()
		eq(t, "requests while offline", sends(r), "")
		r.phone.SetState(gm.StateConnected, "")
		synctest.Wait()
		eq(t, "requests, in order", sends(r), "one | two")
		eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "/two=sent one=sent")
	})
}

func TestAMessageThatWaitedTooLongIsNotSentLate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.phone.ResetCalls()
		r.send("c", "running late, start without me")
		time.Sleep(sendGrace + time.Minute)
		synctest.Wait()
		eq(t, "waiting", r.pending("c"), "running late, start without me=failed")
		eq(t, "why", r.first("c").Error, errOffline)
		r.phone.SetState(gm.StateConnected, "")
		time.Sleep(time.Hour)
		synctest.Wait()
		eq(t, "requests once connected", sends(r), "")
	})
}

// ---- crash points: the app dies at each stage of a send ----

func TestKilledWhileQueued(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.send("c", "hi")
		r.restart(true)
		synctest.Wait()
		eq(t, "requests", sends(r), "hi")
		eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
	})
}

func TestKilledWhileTheRequestWasOut(t *testing.T) {
	for _, lost := range []bool{false, true} {
		t.Run(fmt.Sprint("the phone got it: ", !lost), func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				r := start(t, true, with(chat("c", 5)))
				r.phone.SendHangs, r.phone.SendLost = true, lost
				r.send("c", "hi")
				r.send("c", "and another thing")
				eq(t, "before the kill", r.pending("c"), "hi=sending and another thing=queued")
				r.drain()
				r.e.Shutdown() // dies with the request out
				r.phone.SendHangs = false
				r.phone.EchoDelay = -1 // whatever the phone has, it pushes nothing about it
				r.q = api.NewQueue()
				r.open(true)
				time.Sleep(time.Minute)
				synctest.Wait()
				// Never sent a second time, whichever way it went.
				n := 0
				for _, text := range strings.Split(sends(r), " | ") {
					if text == "hi" {
						n++
					}
				}
				if n != 1 {
					t.Fatalf("\"hi\" was handed to the phone %d times", n)
				}
				if lost {
					eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "hi=failed/and another thing=sent")
					eq(t, "why", r.first("c").Error, errInterrupted)
				} else {
					eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "/and another thing=sent hi=sent")
				}
				// The message behind it waited for the answer, then went.
				eq(t, "requests", sends(r), "hi | and another thing")
			})
		})
	}
}

func TestKilledAfterThePhoneAccepted(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.EchoDelay = -1
		r.send("c", "hi")
		eq(t, "before the kill", r.pending("c"), "hi=sending")
		r.restart(true)
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "shown", r.pending("c")+"/"+r.stored("c"), "/hi=sent")
		eq(t, "requests", sends(r), "hi")
	})
}

func TestARowIsTakenForSendingOnlyOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.send("c", "hi")
		rows, err := r.e.db.Outbox(bg, "c")
		ok(t, err)
		first, err := r.e.db.ClaimOut(bg, rows[0].ID, time.Now())
		ok(t, err)
		second, err := r.e.db.ClaimOut(bg, rows[0].ID, time.Now())
		ok(t, err)
		if !first || second {
			t.Fatalf("claims: %v %v", first, second)
		}
		// And a discarded one can't be claimed at all.
		r.send("c", "two")
		rows, _ = r.e.db.Outbox(bg, "c")
		_, err = r.e.discardSend(bg, api.MessageParams{MessageID: rows[1].TmpID})
		ok(t, err)
		if claimed, _ := r.e.db.ClaimOut(bg, rows[1].ID, time.Now()); claimed {
			t.Fatal("claimed a discarded message")
		}
		if _, err := r.e.discardSend(bg, api.MessageParams{MessageID: rows[0].TmpID}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("discarding one that is being sent: %v", err)
		}
	})
}

// ---- from scheduler_test.dart ----

func TestAScheduledMessageGoesWhenDueNeverEarlyAndSurvivesARestart(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.ResetCalls()
		r.schedule("c", "good morning", 5*time.Minute)
		eq(t, "scheduled", r.scheduled("c"), "good morning=scheduled")
		eq(t, "waiting", r.pending("c"), "")
		if at := r.window(api.ThreadWindowParams{ConvID: "c"}).Scheduled[0].SendAt; at == nil || !at.Equal(time.Now().Add(5*time.Minute)) {
			t.Fatalf("send time %v", at)
		}
		time.Sleep(time.Minute)
		r.restart(true) // restarted before it came due
		synctest.Wait()
		eq(t, "after a restart", r.scheduled("c"), "good morning=scheduled")
		time.Sleep(4*time.Minute - time.Second)
		synctest.Wait()
		eq(t, "a second early", sends(r), "")
		time.Sleep(2 * time.Second)
		synctest.Wait()
		eq(t, "when due", sends(r), "good morning")
		eq(t, "shown", r.scheduled("c")+"/"+r.pending("c")+"/"+r.stored("c"), "//good morning=sent")
	})
}

func TestScheduledWaitsWhileOfflineAndIsHeldWhenLongOverdue(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.phone.ResetCalls()
		r.schedule("c", "soon", time.Minute)
		r.schedule("c", "sooner", 30*time.Second)
		eq(t, "soonest first", r.scheduled("c"), "sooner=scheduled soon=scheduled")
		time.Sleep(3 * time.Minute)
		synctest.Wait()
		eq(t, "requests while offline", sends(r), "")
		r.phone.SetState(gm.StateConnected, "")
		synctest.Wait()
		eq(t, "a few minutes late is fine", sends(r), "sooner | soon")

		// Offline for longer than the grace: held for review, never sent late.
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.schedule("c", "happy birthday", time.Minute)
		time.Sleep(sendGrace + 2*time.Minute)
		r.drain()
		r.phone.SetState(gm.StateConnected, "")
		time.Sleep(time.Hour)
		synctest.Wait()
		eq(t, "requests", sends(r), "sooner | soon")
		eq(t, "left the chat", r.scheduled("c")+"/"+r.pending("c"), "/")
		eq(t, "held", describe(r.e.Status().Held), "happy birthday=held")
		// Discard.
		_, err := r.e.discardSend(bg, api.MessageParams{MessageID: r.e.Status().Held[0].ID})
		ok(t, err)
		eq(t, "held after Discard", len(r.e.Status().Held), 0)
	})
}

func TestAnythingDueBeforeLaunchWaitsForReviewEvenIfOnlyMinutesLate(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.schedule("c", "on my way", time.Minute)
		r.e.Shutdown()
		time.Sleep(3 * time.Minute) // kMessage isn't running when it comes due
		r.phone.ResetCalls()
		r.q = api.NewQueue()
		r.open(true)
		time.Sleep(time.Minute)
		synctest.Wait()
		eq(t, "requests", sends(r), "")
		held := r.e.Status().Held
		eq(t, "held", describe(held), "on my way=held")
		if scopes, _ := r.drain(); !strings.Contains(strings.Join(scopes, " "), "status") {
			t.Fatalf("the app wasn't told: %v", scopes)
		}
		// Send Now.
		_, err := r.e.sendNow(bg, api.MessageParams{MessageID: held[0].ID})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests", sends(r), "on my way")
		eq(t, "held", len(r.e.Status().Held), 0)
	})
}

func TestEditPutsAScheduledMessageBackInTheComposer(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.schedule("c", "draft", time.Hour)
		id := r.window(api.ThreadWindowParams{ConvID: "c"}).Scheduled[0].ID
		dr, err := r.e.editScheduled(bg, api.MessageParams{MessageID: id})
		ok(t, err)
		eq(t, "composer", dr.Text, "draft")
		eq(t, "scheduled", r.scheduled("c"), "")
		if _, err := r.e.editScheduled(bg, api.MessageParams{MessageID: id}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("editing it twice: %v", err)
		}
		// Send Now on a scheduled message sends it without waiting.
		r.phone.ResetCalls()
		r.schedule("c", "now then", time.Hour)
		_, err = r.e.sendNow(bg, api.MessageParams{MessageID: r.window(api.ThreadWindowParams{ConvID: "c"}).Scheduled[0].ID})
		ok(t, err)
		synctest.Wait()
		eq(t, "requests", sends(r), "now then")
	})
}

// Decided for the rebuild: a scheduled message that fails is a Not Delivered
// bubble in its chat, nothing else.
func TestAFailedScheduledSendIsANotDeliveredBubbleOnly(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.schedule("c", "ping", time.Minute)
		r.drain()
		r.phone.FailNext("SendText", errors.New("no service"))
		time.Sleep(2 * time.Minute)
		synctest.Wait()
		eq(t, "shown", r.scheduled("c")+"/"+r.pending("c"), "/ping=failed")
		if _, effects := r.drain(); len(effects) != 0 {
			t.Fatalf("effects: %+v", effects)
		}
		eq(t, "held", len(r.e.Status().Held), 0)
	})
}

// New in the rebuild: Send Later takes the composer's attachments too.
func TestAScheduledMessageCanCarryAttachments(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		photo := tmpFile(t, "cake.jpg", "jpeg")
		ok(t, r.e.db.SetDraftFiles(bg, "c", []string{photo}))
		r.phone.ResetCalls()
		r.schedule("c", "happy birthday!", 10*time.Minute)
		eq(t, "scheduled", r.scheduled("c"), "[cake.jpg]=scheduled happy birthday!=scheduled")
		time.Sleep(11 * time.Minute)
		synctest.Wait()
		eq(t, "requests", len(r.phone.Calls("SendFile"))*10+len(r.phone.Calls("SendText")), 11)
		eq(t, "shown", r.scheduled("c")+"/"+r.pending("c")+"/"+r.stored("c"), "//happy birthday!=sent [cake.jpg]=sent")
	})
}

// ---- reactions and deleting ----

func TestReactingShowsAtOnceAndIsPutBackIfThePhoneRefuses(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)), func(r *rig) {
			r.phone.AddMessages(gm.Message{ID: "m1", ConversationID: "c", Text: "dinner?", Timestamp: time.Now(),
				Reactions: []gm.Reaction{{Emoji: "👍", ParticipantIDs: []string{"p-c", "me"}}}})
		})
		r.show("c", true)
		mine := func() string {
			var out []string
			for _, re := range r.window(api.ThreadWindowParams{ConvID: "c"}).Messages[0].Reactions {
				out = append(out, fmt.Sprintf("%s%d%v", re.Emoji, len(re.ParticipantIDs), re.Mine))
			}
			return strings.Join(out, " ")
		}
		eq(t, "before", mine(), "👍2true")
		// A different emoji replaces mine.
		_, err := r.e.react(bg, api.ReactParams{MessageID: "m1", Emoji: "❤️"})
		ok(t, err)
		eq(t, "at once", mine(), "👍1false ❤️1true")
		synctest.Wait()
		eq(t, "request", fmt.Sprint(r.phone.Calls("React")), "[React[c m1 ❤️ false]]")
		// The same emoji again removes it.
		_, err = r.e.react(bg, api.ReactParams{MessageID: "m1", Emoji: "❤️"})
		ok(t, err)
		synctest.Wait()
		eq(t, "removed", mine(), "👍1false")
		eq(t, "request", fmt.Sprint(r.phone.Calls("React")[1]), "React[c m1 ❤️ true]")
		// Refused: put back, and said.
		r.drain()
		r.phone.FailNext("React", errors.New("nope"))
		_, err = r.e.react(bg, api.ReactParams{MessageID: "m1", Emoji: "😂"})
		ok(t, err)
		synctest.Wait()
		eq(t, "after the refusal", mine(), "👍1false")
		if _, effects := r.drain(); len(effects) != 1 || effects[0].Type != api.EffectError {
			t.Fatalf("effects: %+v", effects)
		}
	})
}

func TestDeletingAMessage(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)), func(r *rig) { history(r, "c", "m", 2, 5) })
		r.show("c", true)
		w := r.window(api.ThreadWindowParams{ConvID: "c"})
		_, err := r.e.deleteMessage(bg, api.MessageParams{MessageID: "m2"})
		ok(t, err)
		eq(t, "request", fmt.Sprint(r.phone.Calls("DeleteMessage")), "[DeleteMessage[m2]]")
		c, err := r.e.threadChanges(bg, api.ThreadChangesParams{ConvID: "c", SinceRev: w.Rev})
		ok(t, err)
		eq(t, "the thread is told", describe(c.Changed), "message m2=deleted")
		hits, err := r.e.db.Search(bg, "message", "", 10)
		ok(t, err)
		eq(t, "search no longer finds it", len(hits), 1)
		r.phone.FailNext("DeleteMessage", errors.New("no"))
		if _, err := r.e.deleteMessage(bg, api.MessageParams{MessageID: "m1"}); api.CodeOf(err) != api.ErrRefused {
			t.Fatalf("got %v", err)
		}
	})
}
