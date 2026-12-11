package engine

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/gm"
	"kmessage/core/gm/gmfake"
)

var bg = context.Background()

type rig struct {
	t     *testing.T
	e     *Engine
	phone *gmfake.Phone
	q     *api.Queue
	dir   string
	guest bool
	// history lets the background history download run (off in most
	// tests, which count the requests of what they test).
	history bool
}

// start makes an engine on a fake phone and opens it. The caller is inside
// a synctest bubble; the engine is shut down when the test ends.
func start(t *testing.T, desktop bool, prepare ...func(*rig)) *rig {
	t.Helper()
	r := &rig{t: t, phone: gmfake.New(), q: api.NewQueue(), dir: t.TempDir()}
	for _, p := range prepare {
		p(r)
	}
	r.open(desktop)
	return r
}

func (r *rig) open(desktop bool) {
	r.t.Helper()
	r.e = New(Options{Dir: r.dir, Phone: r.phone, Queue: r.q, Log: zerolog.Nop(), Desktop: desktop, Guest: r.guest, NoHistory: !r.history})
	if _, err := r.e.Open(bg, api.OpenParams{}); err != nil {
		r.t.Fatal(err)
	}
	e := r.e
	r.t.Cleanup(func() {
		if e.Status().Open {
			e.Shutdown()
		}
	})
	synctest.Wait()
}

// events drains what the engine has queued for the app: effect types, and
// "dirty" once if anything changed.
func (r *rig) effects() []string {
	var out []string
	for {
		ev, ok := r.q.Next(0)
		if !ok {
			return out
		}
		if ev.Effect != nil {
			out = append(out, string(ev.Effect.Type))
		}
	}
}

func (r *rig) conn() api.ConnState { return r.e.Status().Conn }

func (r *rig) calls(method string) int { return len(r.phone.Calls(method)) }

func TestOpenConnectsWhenThereIsASession(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		st := r.e.Status()
		if !st.Open || st.Conn != api.ConnConnected || !st.HasSession || st.SessionStorage != "keyring" || st.DataDir != r.dir {
			t.Fatalf("%+v", st)
		}
		r.e.Shutdown()
		if r.calls("Disconnect") != 1 {
			t.Fatal("shutdown should disconnect")
		}
	})
}

func TestOpenWithoutASessionWaitsForPairing(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, func(r *rig) { r.phone.Session = false })
		if r.conn() != api.ConnDisconnected || r.calls("Connect") != 0 {
			t.Fatalf("conn %s, %d connects", r.conn(), r.calls("Connect"))
		}
		r.effects()
		if _, err := r.e.pair(bg, api.PairParams{Cookies: `{"SID":"a","HSID":"b","SSID":"c","APISID":"d","SAPISID":"e"}`}); err != nil {
			t.Fatal(err)
		}
		synctest.Wait()
		if got := fmt.Sprint(r.effects()); got != "[pair_emoji]" || r.conn() != api.ConnConnected {
			t.Fatalf("effects %s, conn %s", got, r.conn())
		}
		if _, err := r.e.pair(bg, api.PairParams{Cookies: `{"SID":"only"}`}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("incomplete cookies: %v", err)
		}
	})
}

func TestOnlyOneEnginePerDataFolder(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		second := New(Options{Dir: r.dir, Phone: gmfake.New(), Queue: api.NewQueue(), Log: zerolog.Nop()})
		if _, err := second.Open(bg, api.OpenParams{}); api.CodeOf(err) != api.ErrInUse {
			t.Fatalf("got %v, want in_use", err)
		}
		r.e.Shutdown()
		if _, err := second.Open(bg, api.OpenParams{}); err != nil {
			t.Fatalf("after the first let go: %v", err)
		}
		second.Shutdown()
	})
}

func TestCallsBeforeOpenAreRefused(t *testing.T) {
	e := New(Options{Dir: t.TempDir(), Phone: gmfake.New(), Queue: api.NewQueue(), Log: zerolog.Nop()})
	if _, err := e.wake(bg, api.WakeParams{}); api.CodeOf(err) != api.ErrNotOpen {
		t.Fatalf("got %v", err)
	}
}

// From reauth_test.dart: a sign-out is announced once (also across a
// restart), a marker is written for the Android side, and signing in again
// clears both.
func TestSignedOutIsAnnouncedOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		marker := filepath.Join(r.dir, "needs_reauth")
		r.effects()
		r.phone.SetState(gm.StateReauthRequired, "Google account logged out")
		r.phone.SetState(gm.StateReauthRequired, "again")
		synctest.Wait()
		if got := fmt.Sprint(r.effects()); got != "[signed_out]" {
			t.Fatalf("effects %s", got)
		}
		st := r.e.Status()
		if st.Conn != api.ConnSignedOut || !st.SignedOut {
			t.Fatalf("%+v", st)
		}
		if _, err := os.Stat(marker); err != nil {
			t.Fatal("no marker file")
		}
		// Restart while signed out: not announced again.
		r.e.Shutdown()
		r.phone.Session = false
		r.open(true)
		r.phone.SetState(gm.StateReauthRequired, "still")
		synctest.Wait()
		if got := fmt.Sprint(r.effects()); got != "[]" || !r.e.Status().SignedOut {
			t.Fatalf("after restart: effects %s, signedOut %v", got, r.e.Status().SignedOut)
		}
		// Signed in again (any successful connection): cleared.
		r.phone.SetState(gm.StateConnected, "browser active")
		synctest.Wait()
		if got := fmt.Sprint(r.effects()); got != "[signed_in]" || r.e.Status().SignedOut {
			t.Fatalf("after sign-in: effects %s", got)
		}
		if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
			t.Fatal("marker not removed")
		}
	})
}

// With two devices the phone never says "inactive" and nothing happens. With
// a third it does; the engine recovers by the rules and says nothing.
func TestBumpedDesktopRecoversSilently(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		r.effects()
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		if r.conn() != api.ConnInactive || r.calls("Reactivate") != 0 {
			t.Fatalf("conn %s, reactivates %d", r.conn(), r.calls("Reactivate"))
		}
		// Using the window doesn't take the place back.
		r.e.policy.touch()
		time.Sleep(reclaimDelay - time.Second)
		synctest.Wait()
		if r.calls("Reactivate") != 0 {
			t.Fatal("reclaimed early")
		}
		time.Sleep(2 * time.Second)
		synctest.Wait()
		if r.calls("Reactivate") != 1 || r.conn() != api.ConnConnected {
			t.Fatalf("reactivates %d, conn %s", r.calls("Reactivate"), r.conn())
		}
		if got := r.effects(); len(got) != 0 {
			t.Fatalf("the user was told about it: %v", got)
		}
	})
}

func TestBumpedPhoneOnScreenRecoversAfterAPause(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, false)
		// In the background: nothing by itself.
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		time.Sleep(time.Minute)
		synctest.Wait()
		if r.calls("Reactivate") != 0 {
			t.Fatal("a backgrounded phone reclaimed")
		}
		// Coming on screen takes the place back at once.
		_, _ = r.e.setPresence(bg, api.PresenceParams{Foreground: true})
		synctest.Wait()
		if r.calls("Reactivate") != 1 || r.conn() != api.ConnConnected {
			t.Fatalf("reactivates %d, conn %s", r.calls("Reactivate"), r.conn())
		}
		// Bumped while on screen: after the short pause.
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		time.Sleep(phoneReclaimDelay + time.Second)
		synctest.Wait()
		if r.calls("Reactivate") != 2 {
			t.Fatalf("reactivates %d, want 2", r.calls("Reactivate"))
		}
	})
}

func TestEnsureActiveTakesThePlaceForASend(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		if !r.e.ensureActive(bg, 8*time.Second) || r.calls("Reactivate") != 0 {
			t.Fatal("already active: nothing to do")
		}
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		if !r.e.ensureActive(bg, 8*time.Second) || r.calls("Reactivate") != 1 {
			t.Fatalf("reactivates %d", r.calls("Reactivate"))
		}
		// When the phone won't have it, the caller is told after the wait.
		r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
		synctest.Wait()
		r.phone.FailNext("Reactivate", errors.New("timeout"))
		begin := time.Now()
		if r.e.ensureActive(bg, 8*time.Second) {
			t.Fatal("reported active though the reclaim failed")
		}
		if waited := time.Since(begin); waited < 8*time.Second || waited > 9*time.Second {
			t.Fatalf("waited %v", waited)
		}
	})
}

// From background_wake_test.dart, the AndroidBridge.onWake group.
func TestWake(t *testing.T) {
	wake := func(r *rig, fresh bool) api.WakeResult {
		res, err := r.e.wake(bg, api.WakeParams{Fresh: fresh})
		if err != nil {
			r.t.Fatal(err)
		}
		synctest.Wait()
		return res
	}
	t.Run("a connection heard from recently is left alone", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			if res := wake(r, false); !res.CaughtUp || r.calls("Reconnect") != 0 {
				t.Fatalf("%+v, reconnects %d", res, r.calls("Reconnect"))
			}
		})
	})
	t.Run("a silent connection is replaced", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			time.Sleep(2 * time.Minute) // nothing heard: the socket is probably dead
			if res := wake(r, false); !res.CaughtUp || r.calls("Reconnect") != 1 {
				t.Fatalf("%+v, reconnects %d", res, r.calls("Reconnect"))
			}
		})
	})
	t.Run("a process started for this wake doesn't reconnect", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			time.Sleep(2 * time.Minute)
			if res := wake(r, true); !res.CaughtUp || r.calls("Reconnect") != 0 {
				t.Fatalf("%+v, reconnects %d", res, r.calls("Reconnect"))
			}
		})
	})
	t.Run("a failed reconnect is not a catch-up", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			time.Sleep(2 * time.Minute)
			r.phone.FailNext("Reconnect", errors.New("no network"))
			if res := wake(r, false); res.CaughtUp {
				t.Fatal("reported caught up, so the system's notification would be dismissed")
			}
		})
	})
	t.Run("a lost place is taken back instead of reconnecting", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			r.phone.SetState(gm.StateBrowserInactive, "BROWSER_INACTIVE")
			time.Sleep(2 * time.Minute)
			synctest.Wait()
			if res := wake(r, false); !res.CaughtUp || r.calls("Reactivate") != 1 || r.calls("Reconnect") != 0 {
				t.Fatalf("%+v, reactivates %d, reconnects %d", res, r.calls("Reactivate"), r.calls("Reconnect"))
			}
		})
	})
	t.Run("signed out or unpaired: nothing to do", func(t *testing.T) {
		synctest.Test(t, func(t *testing.T) {
			r := start(t, false)
			r.phone.SetState(gm.StateReauthRequired, "logged out")
			synctest.Wait()
			if res := wake(r, false); res.CaughtUp || r.calls("Reconnect") != 0 {
				t.Fatalf("%+v", res)
			}
		})
	})
}

func TestAKeyringLockedSessionIsNotASignOut(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, func(r *rig) { r.phone.FailNext("Connect", gm.ErrSessionLocked) })
		st := r.e.Status()
		if st.Conn != api.ConnSessionLocked || st.SignedOut || !st.HasSession {
			t.Fatalf("%+v", st)
		}
		if got := strings.Join(r.effects(), ","); got != "" {
			t.Fatalf("effects: %s", got)
		}
	})
}

// Every call the app can make is served by the engine, except those that
// belong to later steps (and selfCheck, which the library answers itself).
func TestEveryCallIsServed(t *testing.T) {
	s := api.NewServer()
	New(Options{Dir: t.TempDir(), Phone: gmfake.New(), Queue: api.NewQueue(), Log: zerolog.Nop()}).Register(s)
	if got := strings.Join(s.Missing(), " "); got != "selfCheck checkForUpdate applyUpdate" {
		t.Fatalf("not served: %s", got)
	}
}

// Debug builds offer "Simulate sign-out": the engine behaves as if Google
// had signed the device out, until it connects again.
func TestSimulatedSignOut(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true)
		r.effects()
		_, err := r.e.simulateSignOut(bg, api.None{})
		ok(t, err)
		synctest.Wait()
		if got := fmt.Sprint(r.effects()); got != "[signed_out]" || !r.e.Status().SignedOut {
			t.Fatalf("effects %s, signed out %v", got, r.e.Status().SignedOut)
		}
		r.phone.SetState(gm.StateConnected, "")
		synctest.Wait()
		if r.e.Status().SignedOut {
			t.Fatal("still signed out after connecting")
		}
	})
}

// The dev tool reads a data folder beside the app that is running on it:
// without taking the folder, and without writing a byte.
func TestReadingBesideARunningEngine(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("a", 1), chat("b", 2)), func(r *rig) { history(r, "a", "m", 3, 1) })
		r.show("a", true)
		reader := New(Options{Dir: r.dir, Phone: gmfake.New(), Queue: api.NewQueue(), Log: zerolog.Nop(), ReadOnly: true})
		st, err := reader.Open(bg, api.OpenParams{})
		ok(t, err)
		if !st.Open || st.Conn != api.ConnDisconnected {
			t.Fatalf("%+v", st)
		}
		list, err := reader.chatList(bg, api.ChatListParams{})
		ok(t, err)
		eq(t, "chats", ids(list.Chats), "a b")
		w, err := reader.threadWindow(bg, api.ThreadWindowParams{ConvID: "a"})
		ok(t, err)
		eq(t, "messages", msgIDs(w.Messages), "m3 m2 m1")
		// It sees what the running engine stores meanwhile.
		r.phone.Receive(gm.Message{ID: "m4", ConversationID: "a", Text: "new", Timestamp: time.Now()})
		synctest.Wait()
		w, _ = reader.threadWindow(bg, api.ThreadWindowParams{ConvID: "a"})
		eq(t, "newest", w.Messages[0].ID, "m4")
		// And can change nothing.
		if _, err := reader.setMuted(bg, api.FlagParams{ConvID: "a", On: true}); err == nil {
			t.Fatal("a read-only engine wrote")
		}
		if _, err := reader.sendText(bg, api.SendTextParams{ConvID: "a", Text: "hi"}); err == nil {
			t.Fatal("a read-only engine queued a message")
		}
		reader.Shutdown()
		eq(t, "the running engine still works", r.conn(), api.ConnConnected)
		// A folder with nothing in it is said so, and not created.
		empty := New(Options{Dir: filepath.Join(r.dir, "nothing-here"), Phone: gmfake.New(), Queue: api.NewQueue(), Log: zerolog.Nop(), ReadOnly: true})
		if _, err := empty.Open(bg, api.OpenParams{}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("got %v", err)
		}
		if _, err := os.Stat(filepath.Join(r.dir, "nothing-here")); err == nil {
			t.Fatal("a read-only open created the folder")
		}
	})
}
