package engine

import (
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

// Ported from app/test/session_policy_test.dart (f3e11d2).

func policy(desktop bool) (*slotPolicy, *atomic.Int32) {
	var n atomic.Int32
	p := newSlotPolicy(desktop, func() { n.Add(1) })
	p.foreground = true
	return p, &n
}

func after(d time.Duration) {
	time.Sleep(d)
	synctest.Wait()
}

func TestDesktopTakesItsPlaceBackOnceAfterADelay(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(true)
		defer p.stop()
		p.onBumped(true)
		after(reclaimDelay - time.Second)
		if n.Load() != 0 {
			t.Fatal("reclaimed before the delay")
		}
		after(2 * time.Second)
		if n.Load() != 1 {
			t.Fatalf("reclaims: %d, want 1", n.Load())
		}
		// Using the window doesn't take the place from another device.
		p.touch()
		if n.Load() != 1 {
			t.Fatal("a touch on a computer reclaimed")
		}
		// The request may have failed: it is retried at the slow pace until active.
		after(passiveCheck + time.Second)
		if n.Load() != 2 {
			t.Fatalf("reclaims: %d, want 2", n.Load())
		}
		p.onActive()
		after(3 * passiveCheck)
		if n.Load() != 2 {
			t.Fatal("kept reclaiming after becoming active")
		}
	})
}

func TestDesktopBumpedRightAfterReclaimingOnlyChecksInNowAndThen(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(true)
		defer p.stop()
		p.onBumped(true)
		after(reclaimDelay + time.Second) // reclaims
		p.onActive()
		after(5 * time.Second)
		p.onBumped(true) // bumped again within the contend window: another device is in use
		if !p.isPassive() {
			t.Fatal("should be passive")
		}
		after(reclaimDelay + time.Minute)
		if n.Load() != 1 {
			t.Fatal("reclaimed quickly while another device is in use")
		}
		after(passiveCheck)
		if n.Load() != 2 {
			t.Fatalf("reclaims: %d, want 2 (the periodic check)", n.Load())
		}
	})
}

func TestASendCountsAsTakingThePlace(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(true)
		defer p.stop()
		p.noteReclaim() // e.g. a send took the place
		after(5 * time.Second)
		p.onBumped(true)
		if !p.isPassive() {
			t.Fatal("bumped right after a send: should be passive")
		}
		if n.Load() != 0 {
			t.Fatal("unexpected reclaim")
		}
	})
}

func TestPhoneOnScreenTakesItsPlaceBackAfterAShortPause(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(false)
		defer p.stop()
		p.onBumped(true)
		after(phoneReclaimDelay - time.Second)
		if n.Load() != 0 {
			t.Fatal("reclaimed before the pause")
		}
		after(2 * time.Second)
		if n.Load() != 1 {
			t.Fatalf("reclaims: %d, want 1", n.Load())
		}
	})
}

func TestPhoneTouchedTakesItsPlaceBackAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(false)
		defer p.stop()
		p.onBumped(true)
		p.touch()
		if n.Load() != 1 {
			t.Fatal("a touch should reclaim at once")
		}
		after(phoneReclaimDelay + time.Second)
		if n.Load() != 1 {
			t.Fatal("the pending timer should have been cancelled")
		}
	})
}

func TestPhoneInTheBackgroundNeverReclaimsByItself(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(false)
		defer p.stop()
		p.setForeground(false)
		p.onBumped(true)
		after(time.Hour)
		if n.Load() != 0 {
			t.Fatal("a backgrounded phone reclaimed")
		}
		// Left the screen during the pause: the reclaim is dropped.
		p.setForeground(true) // coming on screen while inactive reclaims at once
		if n.Load() != 1 {
			t.Fatalf("reclaims: %d, want 1", n.Load())
		}
		p.onActive()
		p.onBumped(true)
		p.setForeground(false)
		after(phoneReclaimDelay + time.Second)
		if n.Load() != 1 {
			t.Fatal("reclaimed after going to the background")
		}
	})
}

func TestASessionGoogleRetiredIsReclaimedAtOnce(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, desktop := range []bool{true, false} {
			p, n := policy(desktop)
			p.onBumped(false)
			if n.Load() != 1 {
				t.Fatalf("desktop=%v: not reclaimed at once", desktop)
			}
			p.stop()
		}
		// ...except by a phone in the background.
		p, n := policy(false)
		defer p.stop()
		p.setForeground(false)
		p.onBumped(false)
		after(time.Hour)
		if n.Load() != 0 {
			t.Fatal("a backgrounded phone reclaimed")
		}
	})
}

func TestNothingHappensUntilBumped(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		p, n := policy(true)
		defer p.stop()
		p.touch()
		p.setForeground(false)
		p.setForeground(true)
		after(time.Hour)
		if n.Load() != 0 {
			t.Fatal("the policy acted without being bumped")
		}
	})
}
