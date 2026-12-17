// Package kcore wraps libgm (the Google Messages for Web protocol) behind a
// small, stable API that both the kcli dev tool and the Flutter app use.
package gm

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/exhttp"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/util"
)

// ConnState is the high-level connection state shown in the UI banner.
type ConnState string

const (
	StateDisconnected    ConnState = "disconnected"
	StateConnecting      ConnState = "connecting"
	StateConnected       ConnState = "connected"
	StatePhoneOffline    ConnState = "phone_offline"
	StateBrowserInactive ConnState = "browser_inactive" // another web client took the active session
	StateTransientError  ConnState = "transient_error"
	StateReauthRequired  ConnState = "reauth_required"
)

type EventKind string

const (
	EvState        EventKind = "state"
	EvConversation EventKind = "conversation"
	EvMessage      EventKind = "message"
	EvTyping       EventKind = "typing"
	EvSettings     EventKind = "settings"
	EvSessionSaved EventKind = "session_saved"
	EvAlert        EventKind = "alert"
	EvPairEmoji    EventKind = "pair_emoji"
	// EvThrottle: the phone announced that it is holding pushes back
	// (Throttled true) or has stopped doing so. While it is, asking is the
	// only way to see new messages promptly.
	EvThrottle EventKind = "throttle"
)

type Typing struct {
	ConversationID string `json:"conversationId"`
	Number         string `json:"number,omitempty"`
	Typing         bool   `json:"typing"`
}

type SIM struct {
	Number    string `json:"number,omitempty"`
	Carrier   string `json:"carrier,omitempty"`
	SIMNumber int32  `json:"simNumber"`
	ColorHex  string `json:"color,omitempty"`
}

type Settings struct {
	SIMs []SIM `json:"sims,omitempty"`
	// The phone's RCS chat settings (Google Messages → RCS chats). They can
	// be read but not changed from here. HasRCS is false if the phone sent none.
	HasRCS               bool `json:"hasRcs"`
	RCSEnabled           bool `json:"rcsEnabled"`
	SendReadReceipts     bool `json:"sendReadReceipts"`
	ShowTypingIndicators bool `json:"showTypingIndicators"`
}

func convertSettings(evt *gmproto.Settings) *Settings {
	s := &Settings{}
	for _, sc := range evt.GetSIMCards() {
		s.SIMs = append(s.SIMs, SIM{
			Number:    sc.GetSIMParticipant().GetID(),
			Carrier:   sc.GetSIMData().GetCarrierName(),
			SIMNumber: sc.GetSIMData().GetSIMPayload().GetSIMNumber(),
			ColorHex:  sc.GetSIMData().GetColorHex(),
		})
	}
	if rcs := evt.GetRCSSettings(); rcs != nil {
		s.HasRCS = true
		s.RCSEnabled = rcs.GetIsEnabled()
		s.SendReadReceipts = rcs.GetSendReadReceipts()
		s.ShowTypingIndicators = rcs.GetShowTypingIndicators()
	}
	return s
}

// Event is everything the core pushes up to the UI.
type Event struct {
	Kind         EventKind     `json:"kind"`
	At           time.Time     `json:"at"`
	State        ConnState     `json:"state,omitempty"`
	Detail       string        `json:"detail,omitempty"`
	Conversation *Conversation `json:"conversation,omitempty"`
	Message      *Message      `json:"message,omitempty"`
	Typing       *Typing       `json:"typing,omitempty"`
	Settings     *Settings     `json:"settings,omitempty"`
	IsOld        bool          `json:"isOld,omitempty"` // replayed history on (re)connect
	Throttled    bool          `json:"throttled,omitempty"`
}

type Core struct {
	Log   zerolog.Logger
	Store *SessionStore

	mu      sync.Mutex
	cli     *libgm.Client
	state   ConnState
	convs   map[string]*Conversation
	onEvent func(Event)
	saveMu  sync.Mutex
}

func init() {
	// Shows up in Google Messages > Device pairing.
	util.BrowserDetailsMessage.OS = "kMessage"
}

func New(dataDir string, log zerolog.Logger) *Core {
	return &Core{
		Log:   log,
		Store: NewSessionStore(dataDir),
		state: StateDisconnected,
		convs: map[string]*Conversation{},
	}
}

// OnEvent sets the event sink. Must be set before Connect/Pair.
func (c *Core) OnEvent(fn func(Event)) { c.onEvent = fn }

func (c *Core) emit(evt Event) {
	evt.At = time.Now()
	if fn := c.onEvent; fn != nil {
		fn(evt)
	}
}

func (c *Core) setState(s ConnState, detail string) {
	c.mu.Lock()
	changed := c.state != s
	c.state = s
	c.mu.Unlock()
	if changed || detail != "" {
		c.Log.Info().Str("state", string(s)).Str("detail", detail).Msg("Connection state")
		c.emit(Event{Kind: EvState, State: s, Detail: detail})
	}
}

func (c *Core) State() ConnState {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.state
}

// WaitConnected blocks until the session is active (BROWSER_ACTIVE received)
// or a terminal state is reached. libgm has no explicit "ready" event, so the
// BROWSER_ACTIVE alert after SetActiveSession is the readiness signal.
func (c *Core) WaitConnected(ctx context.Context) error {
	t := time.NewTicker(100 * time.Millisecond)
	defer t.Stop()
	for {
		switch c.State() {
		case StateConnected:
			return nil
		case StateReauthRequired:
			return errors.New("re-authentication required (run `kcli pair` with fresh cookies)")
		}
		select {
		case <-ctx.Done():
			return fmt.Errorf("waiting for connection (state=%s): %w", c.State(), ctx.Err())
		case <-t.C:
		}
	}
}

func (c *Core) client() (*libgm.Client, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.cli == nil {
		return nil, errors.New("not connected")
	}
	return c.cli, nil
}

func (c *Core) newLibgmClient(ad *libgm.AuthData) *libgm.Client {
	cli := libgm.NewClient(ad, nil, c.Log.With().Str("component", "libgm").Logger(), exhttp.SensibleClientSettings)
	cli.SetEventHandler(c.handleEvent)
	return cli
}

// HasSession reports whether a paired session exists on disk.
func (c *Core) HasSession() bool {
	// A session that is there but can't be read right now (keyring locked)
	// still counts: the app must not offer to pair over it.
	return c.Store.Exists()
}

// Connect loads the saved session and starts the long-poll. ctx governs the
// lifetime of the long-poll connection, so pass a long-lived context.
func (c *Core) Connect(ctx context.Context) error {
	ad, err := c.Store.Load()
	if errors.Is(err, ErrSessionKey) || errors.Is(err, ErrSessionDamaged) {
		// The file is there but nothing can read it any more.
		c.setState(StateReauthRequired, err.Error())
		return err
	} else if err != nil {
		return err
	}
	cli := c.newLibgmClient(ad)
	c.mu.Lock()
	c.cli = cli
	c.mu.Unlock()
	c.setState(StateConnecting, "")
	if err := cli.Connect(ctx); err != nil {
		c.classifyFatal(err)
		return fmt.Errorf("connect: %w", err)
	}
	c.saveSession()
	return nil
}

func (c *Core) Disconnect() {
	c.mu.Lock()
	cli := c.cli
	c.mu.Unlock()
	if cli != nil {
		cli.Disconnect()
		c.saveSession()
	}
	c.setState(StateDisconnected, "")
}

// Reconnect drops the long poll and opens a fresh one (which makes libgm
// request the updates it missed). Used when Android wakes the app: a
// backgrounded app's sockets are often already dead while libgm is still
// waiting out its retry backoff.
//
// It keeps the same libgm client. The phone answers every request over the
// long poll, and the client matches each answer to the request waiting for
// it. Replacing the client (Disconnect then Connect) stranded the requests
// made just before or during the swap: a chat being opened as the app woke
// sent its fetch on the old client, the answer came back on the new one with
// nobody waiting for it ("Got unexpected response"), and the fetch hung for
// its full timeout before failing with "context deadline exceeded".
func (c *Core) Reconnect(ctx context.Context) error {
	c.mu.Lock()
	cli := c.cli
	c.mu.Unlock()
	if cli == nil {
		return c.Connect(ctx)
	}
	c.setState(StateConnecting, "")
	// A failure also arrives as ListenFatalError, which sets the state.
	if err := cli.Reconnect(ctx); err != nil {
		return fmt.Errorf("reconnect: %w", err)
	}
	return nil
}

// Pair performs Google-account ("Gaia") pairing using browser cookies. The
// emoji callback is invoked once; the user must tap the same emoji in Google
// Messages on their phone. Blocks until pairing completes or fails.
//
// If a session already exists for the same Google account, Pair first tries
// to just refresh its cookies (no emoji prompt), mirroring the bridge's relogin.
func (c *Core) Pair(ctx context.Context, cookies map[string]string, emoji func(string)) error {
	return c.PairWithContexts(ctx, ctx, cookies, emoji)
}

// PairWithContexts is Pair with separate lifetimes: ctx bounds the pairing
// handshake, connCtx governs the long-poll connection that follows.
func (c *Core) PairWithContexts(ctx, connCtx context.Context, cookies map[string]string, emoji func(string)) error {
	if ad, err := c.Store.Load(); err == nil && ad.IsGoogleAccount() {
		if c.tryReauth(ctx, connCtx, ad, cookies) {
			return nil
		}
	}

	ad := libgm.NewAuthData()
	ad.SetCookies(cookies)
	cli := libgm.NewClient(ad, nil, c.Log.With().Str("component", "libgm").Str("action", "pair").Logger(), exhttp.SensibleClientSettings)
	cli.SetEventHandler(func(evt any) {
		c.Log.Debug().Type("event_type", evt).Msg("Pre-pairing event")
	})
	if err := cli.FetchConfig(ctx); err != nil {
		return fmt.Errorf("fetch config (are the cookies valid?): %w", err)
	}
	e, sess, err := cli.StartGaiaPairing(ctx, ctx, nil)
	if err != nil {
		cli.Disconnect()
		return explainPairError(err)
	}
	emoji(e)
	phoneID, err := cli.FinishGaiaPairing(ctx, sess)
	if err != nil {
		cli.Disconnect()
		return explainPairError(err)
	}
	c.Log.Info().Str("phone_id", phoneID).Str("account", cli.AuthData.Mobile.GetSourceID()).Msg("Paired")
	cli.Disconnect()
	if err := c.Store.Save(cli.AuthData); err != nil {
		return fmt.Errorf("save session: %w", err)
	}
	return c.Connect(connCtx)
}

func (c *Core) tryReauth(ctx, connCtx context.Context, ad *libgm.AuthData, cookies map[string]string) bool {
	ad.SetCookies(cookies)
	cli := c.newLibgmClient(ad)
	if err := cli.FetchConfig(ctx); err != nil {
		c.Log.Warn().Err(err).Msg("Re-auth: fetch config failed; falling back to full pairing")
		return false
	}
	if got, want := cli.Config.GetDeviceInfo().GetEmail(), ad.Mobile.GetSourceID(); got != want {
		c.Log.Warn().Str("new", got).Str("old", want).Msg("Re-auth: different Google account; full pairing")
		return false
	}
	c.mu.Lock()
	old := c.cli
	c.cli = cli
	c.mu.Unlock()
	if old != nil {
		// The signed-out client would otherwise keep polling beside the new one.
		old.Disconnect()
	}
	if err := cli.Connect(connCtx); err != nil {
		c.Log.Warn().Err(err).Msg("Re-auth: connect failed; full pairing")
		return false
	}
	c.Log.Info().Msg("Re-authenticated existing pairing with fresh cookies")
	c.saveSession()
	return true
}

func explainPairError(err error) error {
	switch {
	case errors.Is(err, libgm.ErrNoDevicesFound):
		return fmt.Errorf("no phone found on this Google account; enable 'Device pairing' with your Google account in Google Messages: %w", err)
	case errors.Is(err, libgm.ErrPhoneInactive):
		return fmt.Errorf("phone hasn't been seen in 48h; open Google Messages on it: %w", err)
	case errors.Is(err, libgm.ErrPairingInitTimeout):
		return fmt.Errorf("phone didn't respond; is it online?: %w", err)
	case errors.Is(err, libgm.ErrIncorrectEmoji):
		return fmt.Errorf("wrong emoji tapped on the phone: %w", err)
	case errors.Is(err, libgm.ErrPairingTimeout):
		return fmt.Errorf("timed out waiting for emoji confirmation: %w", err)
	case errors.Is(err, libgm.ErrPairingCancelled):
		return fmt.Errorf("pairing cancelled on the phone: %w", err)
	}
	return err
}

// Unpair removes this device from the Google account and deletes local state.
func (c *Core) Unpair(ctx context.Context) error {
	if cli, err := c.client(); err == nil {
		if err := cli.UnpairGaia(ctx); err != nil {
			c.Log.Warn().Err(err).Msg("Remote unpair failed")
		}
		cli.Disconnect()
	}
	c.mu.Lock()
	c.cli = nil
	c.mu.Unlock()
	c.setState(StateDisconnected, "unpaired")
	return c.Store.Delete()
}

func (c *Core) saveSession() {
	c.saveMu.Lock()
	defer c.saveMu.Unlock()
	cli, err := c.client()
	if err != nil {
		return
	}
	if err := c.Store.Save(cli.AuthData); err != nil {
		c.Log.Err(err).Msg("Failed to save session")
		return
	}
	c.emit(Event{Kind: EvSessionSaved})
}

// isReauthError reports whether err means Google no longer accepts this
// session (signed out, cookies expired, pairing removed), so only signing in
// again helps. Anything else is worth retrying.
func isReauthError(err error) bool {
	if errors.Is(err, events.ErrRequestedEntityNotFound) || errors.Is(err, libgm.ErrNoCookies) ||
		errors.Is(err, events.ErrInvalidCredentials) ||
		// libgm gives up on a pairing the phone keeps rejecting; only a
		// new sign-in fixes either.
		errors.Is(err, libgm.ErrPairingKeysRejected) || errors.Is(err, libgm.ErrPairingPermissionDenied) {
		return true
	}
	var httpErr events.HTTPError
	return errors.As(err, &httpErr) && httpErr.Resp != nil &&
		(httpErr.Resp.StatusCode == 401 || httpErr.Resp.StatusCode == 403)
}

func (c *Core) classifyFatal(err error) {
	if isReauthError(err) {
		c.setState(StateReauthRequired, err.Error())
		return
	}
	c.setState(StateTransientError, err.Error())
}

// Reactivate takes the active web session; the app calls it when its
// session policy says so (user interaction, a wake-up, a periodic check).
func (c *Core) Reactivate(ctx context.Context) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	return cli.SetActiveSession(ctx)
}

func (c *Core) handleEvent(raw any) {
	switch evt := raw.(type) {
	case *events.ClientReady:
		c.setState(StateConnected, "ready")
		for _, conv := range evt.Conversations {
			cv := c.cacheConversation(conv)
			c.emit(Event{Kind: EvConversation, Conversation: cv, IsOld: true})
		}
	case *events.ListenFatalError:
		c.classifyFatal(evt.Error)
	case *events.ListenTemporaryError:
		c.setState(StateTransientError, evt.Error.Error())
	case *events.ListenRecovered:
		c.setState(StateConnected, "recovered")
	case *events.PhoneNotResponding:
		c.setState(StatePhoneOffline, "")
	case *events.PhoneRespondingAgain:
		c.setState(StateConnected, "phone back")
	case *events.PingFailed:
		if errors.Is(evt.Error, events.ErrRequestedEntityNotFound) {
			c.setState(StateReauthRequired, "unpaired (404 on ping)")
		} else if evt.ErrorCount > 1 {
			c.setState(StateTransientError, evt.Error.Error())
		}
	case *events.HackySetActiveMayFail:
		go func() {
			if cli, err := c.client(); err == nil {
				_ = cli.SetActiveSession(context.Background())
			}
		}()
	case *gmproto.RevokePairData:
		c.setState(StateReauthRequired, "pairing revoked from phone")
	case *events.GaiaLoggedOut:
		c.setState(StateReauthRequired, "Google account logged out")
	case *events.AuthTokenRefreshed:
		go c.saveSession()
	case *events.PairSuccessful:
		go c.saveSession()
	case *events.NoDataReceived:
		c.Log.Warn().Msg("No data received recently")
	case *gmproto.UserAlertEvent:
		c.handleAlert(evt)
	case *gmproto.Conversation:
		cv := c.cacheConversation(evt)
		c.emit(Event{Kind: EvConversation, Conversation: cv})
	case *libgm.WrappedMessage:
		c.emit(Event{Kind: EvMessage, Message: convertMessage(evt.Message), IsOld: evt.IsOld})
	case *gmproto.TypingData:
		c.emit(Event{Kind: EvTyping, Typing: &Typing{
			ConversationID: evt.GetConversationID(),
			Number:         evt.GetUser().GetNumber(),
			Typing:         evt.GetType() == gmproto.TypingTypes_STARTED_TYPING,
		}})
	case *gmproto.Settings:
		c.emit(Event{Kind: EvSettings, Settings: convertSettings(evt)})
	case *events.AccountChange:
		c.Log.Info().Any("evt", evt).Msg("Account change")
	default:
		c.Log.Debug().Type("event_type", raw).Msg("Unhandled event")
	}
}

func (c *Core) handleAlert(evt *gmproto.UserAlertEvent) {
	t := evt.GetAlertType()
	switch t {
	case gmproto.AlertType_BROWSER_INACTIVE,
		gmproto.AlertType_BROWSER_INACTIVE_FROM_TIMEOUT,
		gmproto.AlertType_BROWSER_INACTIVE_FROM_INACTIVITY:
		// Another device has the phone's attention. What to do about it is
		// the engine's decision (engine/policy.go), not this layer's.
		c.setState(StateBrowserInactive, t.String())
	case gmproto.AlertType_BROWSER_ACTIVE:
		c.setState(StateConnected, "browser active")
	case gmproto.AlertType_PUSH_THROTTLING, gmproto.AlertType_PUSH_THROTTLE_STARTED,
		gmproto.AlertType_PUSH_THROTTLE_STARTED_IN_DARK_LAUNCH, gmproto.AlertType_PUSH_THROTTLING_IN_DARK_LAUNCH:
		c.emit(Event{Kind: EvThrottle, Throttled: true, Detail: t.String()})
	case gmproto.AlertType_PUSH_THROTTLE_ENDED, gmproto.AlertType_PUSH_THROTTLE_ENDED_IN_DARK_LAUNCH:
		c.emit(Event{Kind: EvThrottle, Detail: t.String()})
	default:
		c.emit(Event{Kind: EvAlert, Detail: t.String()})
	}
}

func (c *Core) cacheConversation(conv *gmproto.Conversation) *Conversation {
	cv := convertConversation(conv)
	c.mu.Lock()
	c.convs[cv.ID] = cv
	c.mu.Unlock()
	return cv
}

func (c *Core) conversation(ctx context.Context, id string) (*Conversation, error) {
	c.mu.Lock()
	cv, ok := c.convs[id]
	c.mu.Unlock()
	if ok {
		return cv, nil
	}
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	raw, err := cli.GetConversation(ctx, id)
	if err != nil {
		return nil, fmt.Errorf("get conversation %s: %w", id, err)
	}
	return c.cacheConversation(raw), nil
}
