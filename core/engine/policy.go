package engine

import (
	"sync"
	"time"
)

// The phone pushes updates to two kMessage-type devices at once
// (docs/protocol-notes.md). With a computer and one phone nothing here ever
// runs. From a third device on, the phone tells one of them it is no longer
// "active", and that one hears nothing until it takes its place back, which
// in turn bumps another. If every device took it back at once they would
// bump each other every few seconds and all miss updates, so taking it back
// follows rules. The phone app, while it is on screen, is the one that keeps
// its place:
//
//   - Phone, on screen: takes it back a few seconds after losing it (at once
//     when touched). The pause lets a computer finish a check.
//   - Phone, in the background: never by itself. The next wake-up does.
//   - Computer: to send a message, never just because the window is used.
//     After being bumped it takes its place back once, a little later. If it
//     is bumped again right after, the other devices are in use: it then only
//     checks in every few minutes.
//   - Google also retires idle sessions by itself; that isn't a contest, so
//     the place is taken back at once (unless a backgrounded phone).
//
// None of this is shown to the user: they can't control which device the
// phone favours. Only an action that fails because of it is reported.
const (
	// reclaimDelay: how long a computer waits before taking its place back.
	reclaimDelay = 15 * time.Second
	// phoneReclaimDelay: how long an on-screen phone waits, long enough for a
	// computer's periodic check to fetch what it missed.
	phoneReclaimDelay = 4 * time.Second
	// contendWindow: bumped this soon after taking the place means another
	// device is in use.
	contendWindow = 20 * time.Second
	// passiveCheck: how often a computer that keeps being bumped checks in.
	passiveCheck = 5 * time.Minute
)

// slotPolicy decides when this device takes its place back.
type slotPolicy struct {
	mu      sync.Mutex
	desktop bool
	// reclaim asks the phone to make this device active. It is called
	// without the lock held and must not block.
	reclaim func()

	foreground  bool
	lastReclaim time.Time
	timer       *time.Timer
	inactive    bool
	byOther     bool
	passive     bool
	stopped     bool
}

func newSlotPolicy(desktop bool, reclaim func()) *slotPolicy {
	return &slotPolicy{desktop: desktop, reclaim: reclaim}
}

func (p *slotPolicy) stopTimer() {
	if p.timer != nil {
		p.timer.Stop()
		p.timer = nil
	}
}

// noteReclaim records that the place was just asked for (by these rules, a
// send, a wake-up).
func (p *slotPolicy) noteReclaim() {
	p.mu.Lock()
	p.lastReclaim = time.Now()
	p.mu.Unlock()
}

func (p *slotPolicy) take() {
	p.noteReclaim()
	p.reclaim()
}

// touch: the user did something here.
func (p *slotPolicy) touch() {
	p.mu.Lock()
	// On a computer, using the window doesn't take the place from another
	// device; a retired session (or a reclaim that failed) is retried.
	if !p.inactive || (p.desktop && p.byOther) || p.stopped {
		p.mu.Unlock()
		return
	}
	p.stopTimer()
	p.mu.Unlock()
	p.take()
}

// setForeground: the app came on screen or left it.
func (p *slotPolicy) setForeground(on bool) {
	p.mu.Lock()
	p.foreground = on
	p.mu.Unlock()
	if on {
		p.touch()
	}
}

// onBumped: the phone said this device is no longer active. byOther: another
// device took the place (as opposed to Google retiring an idle session).
func (p *slotPolicy) onBumped(byOther bool) {
	p.mu.Lock()
	if p.stopped {
		p.mu.Unlock()
		return
	}
	p.inactive, p.byOther = true, byOther
	p.stopTimer()
	switch {
	case !byOther:
		now := p.desktop || p.foreground
		p.mu.Unlock()
		if now {
			p.take()
		}
		return
	case !p.desktop:
		// In the background the next wake-up takes the place back.
		if p.foreground {
			p.timer = time.AfterFunc(phoneReclaimDelay, p.phoneReclaim)
		}
	default:
		p.passive = !p.lastReclaim.IsZero() && time.Since(p.lastReclaim) < contendWindow
		wait := reclaimDelay
		if p.passive {
			wait = passiveCheck
		}
		p.timer = time.AfterFunc(wait, p.autoReclaim)
	}
	p.mu.Unlock()
}

func (p *slotPolicy) phoneReclaim() {
	p.mu.Lock()
	p.timer = nil
	ok := p.foreground && p.inactive && !p.stopped
	p.mu.Unlock()
	if ok {
		p.take()
	}
}

func (p *slotPolicy) autoReclaim() {
	p.mu.Lock()
	if !p.inactive || p.stopped {
		p.mu.Unlock()
		return
	}
	// If the request fails (offline, say) nothing reports back: try again at
	// the slow pace. Becoming active cancels this.
	p.timer = time.AfterFunc(passiveCheck, p.autoReclaim)
	p.mu.Unlock()
	p.take()
}

// onActive: this device is active again (or the connection changed state).
func (p *slotPolicy) onActive() {
	p.mu.Lock()
	p.inactive = false
	p.stopTimer()
	p.mu.Unlock()
}

// isPassive: bumped and only checking in now and then (a computer).
func (p *slotPolicy) isPassive() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.inactive && p.passive
}

func (p *slotPolicy) stop() {
	p.mu.Lock()
	p.stopped = true
	p.stopTimer()
	p.mu.Unlock()
}
