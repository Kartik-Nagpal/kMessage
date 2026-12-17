package engine

import (
	"context"
	"errors"
	"os"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// connState maps the connection's state to what the app is told.
func connState(s gm.ConnState) api.ConnState {
	switch s {
	case gm.StateConnecting:
		return api.ConnConnecting
	case gm.StateConnected:
		return api.ConnConnected
	case gm.StatePhoneOffline:
		return api.ConnPhoneOffline
	case gm.StateBrowserInactive:
		return api.ConnInactive
	case gm.StateTransientError:
		return api.ConnError
	case gm.StateReauthRequired:
		return api.ConnSignedOut
	}
	return api.ConnDisconnected
}

func (e *Engine) connect() {
	err := e.phone.Connect(e.ctx)
	switch {
	case err == nil:
	case errors.Is(err, gm.ErrSessionLocked):
		// The sign-in is there but can't be read right now (keyring locked).
		// It must never be overwritten or offered for re-pairing.
		e.setConn(api.ConnSessionLocked)
	default:
		e.log.Warn().Err(err).Msg("connect failed")
	}
}

func (e *Engine) setConn(c api.ConnState) {
	e.mu.Lock()
	changed := e.conn != c
	e.conn = c
	e.mu.Unlock()
	if changed {
		e.q.MarkDirty("status")
	}
}

// onPush receives what the phone pushes. It runs on the connection's own
// goroutine, which must never be held up, so it only queues.
func (e *Engine) onPush(ev gm.Event) {
	e.mu.Lock()
	e.inbox = append(e.inbox, ev)
	e.lastEvent = time.Now()
	e.mu.Unlock()
	select {
	case e.inboxSignal <- struct{}{}:
	default:
	}
}

// loop handles pushed events one at a time, in order.
func (e *Engine) loop() {
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-e.inboxSignal:
		}
		for {
			e.mu.Lock()
			if len(e.inbox) == 0 {
				e.mu.Unlock()
				break
			}
			ev := e.inbox[0]
			e.inbox = e.inbox[1:]
			e.mu.Unlock()
			e.handle(ev)
		}
	}
}

func (e *Engine) handle(ev gm.Event) {
	switch ev.Kind {
	case gm.EvState:
		e.onState(ev)
	case gm.EvConversation:
		e.onConversation(ev.Conversation)
	case gm.EvMessage:
		e.onMessage(ev.Message, !ev.IsOld)
	case gm.EvTyping:
		e.onTyping(ev.Typing)
	case gm.EvSettings:
		e.onSettings(ev.Settings)
	case gm.EvThrottle:
		e.onThrottle(ev.Throttled)
	}
}

func (e *Engine) onState(ev gm.Event) {
	next := connState(ev.State)
	e.mu.Lock()
	was := e.conn
	e.mu.Unlock()
	if next == api.ConnInactive {
		if was != next {
			// Another device took the phone's attention, or Google retired
			// an idle session. Recovered by the rules, silently.
			e.policy.onBumped(ev.Detail == "BROWSER_INACTIVE")
		}
	} else {
		e.policy.onActive()
	}
	e.setConn(next)
	switch next {
	case api.ConnSignedOut:
		e.onSignedOut()
	case api.ConnConnected:
		e.onSignedIn()
		if was != api.ConnConnected {
			e.onConnected(was)
		}
	}
}

// onConnected runs when the connection (or this device's place) comes back.
// Whatever was pushed meanwhile may have been missed, so ask.
func (e *Engine) onConnected(was api.ConnState) {
	e.signalWants()
	e.pump() // messages that waited for the connection
	e.resumeAvatars()
	e.goSafely(func() {
		if err := e.catchUp(e.ctx); errors.As(err, new(partialCatchUp)) {
			// The list was read: what follows may go ahead.
			e.log.Warn().Err(err).Msg("catching up after connecting was incomplete")
		} else if err != nil {
			e.log.Warn().Err(err).Msg("catching up after connecting failed")
			return
		}
		// Mark as Read taps that waited for the connection: now that the
		// phone has said what each chat's newest message is.
		if d, err := e.opened(); err == nil {
			e.runPendingReads(d)
		}
		e.refreshContacts(false)
		e.maybeStartHistory()
	})
}

// onSignedOut: Google no longer accepts the sign-in. Said once (also across
// restarts, through a marker file the Android side reads too); everything
// else is kept.
func (e *Engine) onSignedOut() {
	e.mu.Lock()
	already := e.signedOut
	e.signedOut = true
	e.mu.Unlock()
	if already {
		return
	}
	if f, err := os.OpenFile(e.signedOutMarker(), os.O_CREATE|os.O_WRONLY, 0o600); err == nil {
		f.Close()
	}
	e.q.Effect(api.Effect{Type: api.EffectSignedOut})
	e.q.MarkDirty("status")
}

func (e *Engine) onSignedIn() {
	e.mu.Lock()
	was := e.signedOut
	e.signedOut = false
	e.mu.Unlock()
	_, err := os.Stat(e.signedOutMarker())
	if !was && err != nil {
		return
	}
	os.Remove(e.signedOutMarker())
	e.q.Effect(api.Effect{Type: api.EffectSignedIn})
	e.q.MarkDirty("status")
}

// reclaim asks the phone to make this device active again. One request at a
// time: callers that arrive while one is out wait for it.
func (e *Engine) reclaim(ctx context.Context) error {
	e.mu.Lock()
	if e.conn != api.ConnInactive {
		e.mu.Unlock()
		return nil
	}
	if wait := e.reclaiming; wait != nil {
		e.mu.Unlock()
		select {
		case <-wait:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	done := make(chan struct{})
	e.reclaiming = done
	e.mu.Unlock()
	defer func() {
		e.mu.Lock()
		e.reclaiming = nil
		e.mu.Unlock()
		close(done)
	}()
	e.policy.noteReclaim()
	rctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	if err := e.phone.Reactivate(rctx); err != nil {
		e.log.Warn().Err(err).Msg("taking the active place back failed")
		return err
	}
	return nil
}

// waitFor waits until cond holds for the connection state, up to timeout.
func (e *Engine) waitFor(ctx context.Context, timeout time.Duration, cond func(api.ConnState) bool) bool {
	deadline := time.Now().Add(timeout)
	for {
		e.mu.Lock()
		c := e.conn
		e.mu.Unlock()
		if cond(c) {
			return true
		}
		if !time.Now().Before(deadline) {
			return false
		}
		select {
		case <-ctx.Done():
			return false
		case <-time.After(100 * time.Millisecond):
		}
	}
}

// ensureActive makes sure this device is the active one before something
// that needs it (a send). It reports whether it is.
func (e *Engine) ensureActive(ctx context.Context, timeout time.Duration) bool {
	e.mu.Lock()
	inactive := e.conn == api.ConnInactive
	e.mu.Unlock()
	if !inactive {
		return true
	}
	if e.guest {
		return false
	}
	e.goSafely(func() { _ = e.reclaim(e.ctx) })
	return e.waitFor(ctx, timeout, func(c api.ConnState) bool { return c != api.ConnInactive })
}

func (e *Engine) pair(ctx context.Context, p api.PairParams) (api.None, error) {
	if _, err := e.opened(); err != nil {
		return api.None{}, err
	}
	cookies, err := gm.ParseCookies([]byte(p.Cookies))
	if err != nil {
		return api.None{}, api.Errorf(api.ErrInvalid, "%v", err)
	}
	pctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	err = e.phone.PairWithContexts(pctx, e.ctx, cookies, func(emoji string) {
		e.q.Effect(api.Effect{Type: api.EffectPairEmoji, Text: emoji})
	})
	if err != nil {
		return api.None{}, api.Errorf(api.ErrRefused, "%v", err)
	}
	e.q.MarkDirty("status")
	return api.None{}, nil
}

func (e *Engine) unpair(ctx context.Context, _ api.None) (api.None, error) {
	uctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	err := e.phone.Unpair(uctx)
	e.q.MarkDirty("status")
	return api.None{}, err
}

// The system woke the app because a message arrived (Android). The live
// connection of a backgrounded app is often already dead while the library
// is still waiting out its retry, so: reconnect unless something was heard
// recently, take the active place back if it was lost, then fetch.
const (
	aliveWindow    = 60 * time.Second
	reconnectPause = 5 * time.Second
	wakeConnectMax = 20 * time.Second
)

func (e *Engine) wake(ctx context.Context, p api.WakeParams) (api.WakeResult, error) {
	fail := api.WakeResult{EffectSeq: e.q.LastEffect()}
	if _, err := e.opened(); err != nil {
		return fail, err
	}
	e.mu.Lock()
	signedOut := e.signedOut
	e.mu.Unlock()
	if !e.phone.HasSession() || signedOut {
		return fail, nil
	}
	if !e.freshen(ctx, p.Fresh) {
		// Not caught up: the system's own notification must stay.
		return fail, nil
	}
	// A wake-up that arrives during a catch-up may be for a message that
	// catch-up was too early to see: it gets one more.
	joined := e.inFlight("catchup")
	err := e.catchUp(ctx)
	if err == nil && joined {
		err = e.catchUp(ctx)
	}
	if err != nil {
		// Including a chat that couldn't be fetched: its message hasn't been
		// shown here, so the system's notification for it stays.
		e.log.Warn().Err(err).Msg("wake: not caught up")
		return fail, nil
	}
	// Everything this wake-up found has been announced once the gathered
	// messages are out: the app shows effects up to EffectSeq, and only
	// then lets the system's notification go.
	e.settleNotifications(ctx)
	return api.WakeResult{CaughtUp: true, EffectSeq: e.q.LastEffect()}, nil
}
