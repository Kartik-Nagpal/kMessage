// Package engine is kMessage itself, minus the screen: it owns the database
// and the connection to the phone, keeps the two in step, and decides what
// to send, what to fetch and what to announce. The app (or kcli) tells it
// what the user wants through the calls in package api and redraws when the
// engine says something changed.
//
// The rule everything here follows: what the phone answers to a question is
// the truth; what it pushes is only a hint to ask sooner. Pushes can be
// late, replayed or missing, and nothing says when one was lost, so no state
// is ever built on having seen every push.
package engine

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
	"kmessage/core/importer"
	"kmessage/core/lock"
	"kmessage/core/update"
)

// Options is what an Engine is made from.
type Options struct {
	// Dir is the data folder.
	Dir string
	// Phone is the connection to Google Messages (gm.Core, or a fake).
	Phone gm.Client
	// Queue is where changes and effects for the app go.
	Queue *api.Queue
	Log   zerolog.Logger
	// Desktop: a computer (true) or a phone (false). They follow different
	// rules for taking the phone's attention back (see policy.go).
	Desktop bool
	// Offline: never connect. Only what is stored can be read.
	Offline bool
	// Guest: this engine is a visitor on another device's sign-in (the dev
	// tool beside the running app). It reads from the phone and stores what
	// it reads, and does nothing else there: it never takes the phone's
	// attention, marks nothing read and sends no changes.
	Guest bool
	// NoHistory: don't download history in the background.
	NoHistory bool
	// Updates is where updates come from (nil: the project's GitHub
	// releases). InstallDir, if set, says where the installed app is, and
	// Platform which build this is (tests).
	Updates    *update.Source
	InstallDir func() (dir string, ok bool, why string)
	Platform   string
	// ReadOnly: look at the data of a kMessage that may be running. The
	// data folder isn't taken, nothing is imported or written, and the phone
	// is never contacted; only calls that read work.
	ReadOnly bool
}

// Engine is one running kMessage on one data folder.
type Engine struct {
	dir      string
	phone    gm.Client
	q        *api.Queue
	log      zerolog.Logger
	desktop  bool
	offline  bool
	guest    bool
	noHist   bool
	readOnly bool
	policy   *slotPolicy

	ctx    context.Context
	cancel context.CancelFunc
	wg     sync.WaitGroup

	mu          sync.Mutex
	lock        *lock.Lock
	db          *db.DB
	conn        api.ConnState
	signedOut   bool
	imp         api.ImportProgress
	presence    api.PresenceParams
	lastEvent   time.Time // last thing heard from the phone
	lastReconn  time.Time
	reclaiming  chan struct{} // non-nil while a reclaim request is out
	inbox       []gm.Event    // pushed events waiting for the loop
	inboxSignal chan struct{}

	flights      map[string]*flight   // requests in progress that callers share
	leftChecked  map[string]bool      // chats already looked for after going missing from the inbox list
	typing       map[string]time.Time // chat -> when its typing indicator runs out
	loadingOlder map[string]bool
	startReached map[string]bool // chats whose first message the phone has shown us this run
	report       map[string]bool // chats being blocked with "report spam"
	phoneRCS     *api.PhoneSettings
	unread       int   // last unread count told to the app
	committed    int64 // highest revision whose messages are in the database
	wantSeq      int64
	clock        atomic.Int64 // orders "a report was asked for" against "the phone made a change": see tick
	throttled    bool
	mark         time.Time // the notification mark (see notifyMark)

	settings    api.EngineSettings
	notified    map[string]bool      // messages announced this run
	notifiedAt  map[string]time.Time // chat -> newest message announced this run
	replayed    []*gm.Message        // messages gathered for one announcement (see notify.go)
	replayFlush chan struct{}        // closed when the gathered messages have been announced
	// The updater: this copy's version, where updates come from, and what
	// is known about a newer one.
	app struct {
		Version, Variant string
		Build            int
	}
	updates    *update.Source
	installDir func() (string, bool, string)
	platform   func() string
	update     api.UpdateInfo

	hist historyState // the background history download (history.go)

	fullAsked   map[string]bool // full-size files asked for this run, "<message>/<attachment>"
	fullQueue   [][2]string
	fullRunning bool
	draftSeq    int
	// Contact and group pictures: when each was last asked for (loaded on
	// first use), and those waiting to be fetched.
	avatarChecked map[string]int64
	avatarPending map[string]bool
	avatarRunning bool
	started       time.Time           // when this run began: scheduled messages due before it are held
	senders       map[string]int      // chats whose outgoing messages are being sent
	watching      map[string]*watched // sends the phone accepted and hasn't confirmed, by tmp id
	leftSending   map[int64]bool      // outbox rows found "sending" at startup
	outSignal     chan struct{}

	// writeMu makes "take the next revision, write the rows" one step, so a
	// reader that has seen revision N has seen every row stamped up to N.
	writeMu    sync.Mutex
	wantSignal chan struct{}
}

// New makes an Engine. Nothing happens until Open.
func New(o Options) *Engine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		dir: o.Dir, phone: o.Phone, q: o.Queue, log: o.Log, desktop: o.Desktop, offline: o.Offline || o.ReadOnly, guest: o.Guest, noHist: o.NoHistory, readOnly: o.ReadOnly,
		ctx: ctx, cancel: cancel, conn: api.ConnDisconnected, inboxSignal: make(chan struct{}, 1),
		flights: map[string]*flight{}, leftChecked: map[string]bool{}, typing: map[string]time.Time{},
		loadingOlder: map[string]bool{}, startReached: map[string]bool{}, report: map[string]bool{},
		wantSignal: make(chan struct{}, 1), outSignal: make(chan struct{}, 1),
		senders: map[string]int{}, watching: map[string]*watched{}, leftSending: map[int64]bool{},
		notified: map[string]bool{}, notifiedAt: map[string]time.Time{}, settings: defaultSettings(),
		fullAsked: map[string]bool{}, avatarPending: map[string]bool{},
	}
	e.updates, e.installDir = o.Updates, o.InstallDir
	if e.updates == nil {
		e.updates = update.GitHub()
	}
	if e.installDir == nil {
		e.installDir = update.InstallDir
	}
	e.platform = update.Platform
	if o.Platform != "" {
		e.platform = func() string { return o.Platform }
	}
	e.policy = newSlotPolicy(o.Desktop, func() {
		if !e.guest {
			e.goSafely(func() { _ = e.reclaim(e.ctx) })
		}
	})
	// On a phone "on screen" is reported by the app; a computer counts as
	// present until told otherwise.
	e.policy.foreground = o.Desktop
	// A computer is always in a state to download history; a phone says
	// when it is (setConditions).
	e.hist.allowed = o.Desktop
	e.hist.p.Phase = api.HistoryIdle
	return e
}

func (e *Engine) goSafely(fn func()) {
	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		defer func() {
			if p := recover(); p != nil {
				e.log.Error().Interface("panic", p).Msg("engine task panicked")
			}
		}()
		fn()
	}()
}

func (e *Engine) signedOutMarker() string { return filepath.Join(e.dir, "needs_reauth") }

// Open takes the data folder, imports the old cache if this is the first
// run of the rebuilt app, opens the database and starts the connection.
func (e *Engine) Open(ctx context.Context, p api.OpenParams) (api.Status, error) {
	e.mu.Lock()
	if e.db != nil {
		e.mu.Unlock()
		return e.Status(), nil
	}
	if e.readOnly {
		e.mu.Unlock()
		return e.openReadOnly(ctx)
	}
	if e.lock == nil {
		l, err := lock.Acquire(e.dir)
		if errors.Is(err, lock.ErrHeld) {
			e.mu.Unlock()
			return api.Status{}, api.Errorf(api.ErrInUse, "kMessage is already running with this data folder.")
		} else if err != nil {
			e.mu.Unlock()
			return api.Status{}, err
		}
		e.lock = l
	}
	e.mu.Unlock()

	if importer.Needed(e.dir) {
		e.setImport(api.ImportProgress{Running: true})
		var last time.Time
		rep, err := importer.Run(ctx, e.dir, func(done, total int64) {
			if time.Since(last) > 100*time.Millisecond || done == total {
				last = time.Now()
				e.setImport(api.ImportProgress{Running: true, Done: done, Total: total})
			}
		})
		if err != nil {
			e.log.Error().Err(err).Msg("import of the old cache failed")
			e.setImport(api.ImportProgress{Error: err.Error()})
			return api.Status{}, api.Errorf(api.ErrInternal, "Your messages from the previous version couldn't be brought over. Nothing was lost; try again. (%v)", err)
		}
		e.log.Info().Int64("messages", rep.Messages).Int64("chats", rep.Conversations).Float64("seconds", rep.Seconds).Msg("imported the old cache")
		e.setImport(api.ImportProgress{Done: rep.Messages, Total: rep.Messages})
	}

	d, err := db.Open(filepath.Join(e.dir, importer.NewName))
	if err != nil {
		return api.Status{}, err
	}
	max, err := d.MaxRev(ctx)
	if err != nil {
		d.Close()
		return api.Status{}, err
	}
	e.q.SetRev(max)
	// Changes the phone was asked for in an earlier run have had their answer.
	if err := d.DropSentWants(ctx); err != nil {
		d.Close()
		return api.Status{}, err
	}
	unread, _ := d.UnreadCount(ctx)
	// Messages whose send was cut off by the end of the last run.
	left, err := d.OutboxAll(ctx)
	if err != nil {
		d.Close()
		return api.Status{}, err
	}
	if p.SessionKey != "" {
		key, err := base64.StdEncoding.DecodeString(p.SessionKey)
		if err != nil || len(key) != 32 {
			d.Close()
			return api.Status{}, api.Errorf(api.ErrInvalid, "the session key must be 32 bytes, base64")
		}
		e.phone.SetSessionKey(key)
	}
	e.mu.Lock()
	e.db = d
	e.committed, e.unread, e.started = max, unread, time.Now()
	e.app.Version, e.app.Build, e.app.Variant = p.AppVersion, p.AppBuild, p.Variant
	e.update = api.UpdateInfo{Current: p.AppVersion, Variant: p.Variant}
	if p.UpdateURL != "" {
		at := update.GitHub()
		at.Web, at.API = p.UpdateURL, p.UpdateURL+"/api"
		e.updates = at
	}
	for _, o := range left {
		if o.State == db.OutSending {
			e.leftSending[o.ID] = true
		}
	}
	e.phoneRCS = loadPhoneRCS(ctx, d)
	e.settings = loadSettings(ctx, d)
	e.cleanDrafts(ctx, d)
	e.hist.p.MessagesStored, _ = d.MessageCount(ctx)
	if raw, ok, _ := d.KV(ctx, "history_completed_at"); ok {
		var us int64
		if _, err := fmt.Sscan(raw, &us); err == nil && us > 0 {
			at := time.UnixMicro(us)
			e.hist.p.LastCompleted = &at
		}
	}
	_, err = os.Stat(e.signedOutMarker())
	e.signedOut = err == nil
	e.mu.Unlock()

	e.phone.OnEvent(e.onPush)
	e.goSafely(e.loop)
	e.goSafely(e.wantLoop)
	e.goSafely(e.outLoop)
	if !e.offline && !e.guest {
		e.goSafely(e.updateLoop)
		// What an earlier update moved aside (Windows), now that the old
		// program has exited.
		if dir, ok, _ := e.installDir(); ok {
			update.CleanLeftovers(dir)
		}
	}
	if e.phone.HasSession() && !e.offline {
		e.goSafely(func() { e.connect() })
	}
	e.q.MarkDirty("status", "chats")
	return e.Status(), nil
}

// openReadOnly opens what is stored without touching it.
func (e *Engine) openReadOnly(ctx context.Context) (api.Status, error) {
	d, err := db.OpenReadOnly(filepath.Join(e.dir, importer.NewName))
	if errors.Is(err, os.ErrNotExist) {
		return api.Status{}, api.Errorf(api.ErrNotFound, "Nothing is stored in this data folder yet.")
	} else if err != nil {
		return api.Status{}, err
	}
	max, _ := d.MaxRev(ctx)
	unread, _ := d.UnreadCount(ctx)
	e.mu.Lock()
	e.db = d
	e.committed, e.unread, e.started = max, unread, time.Now()
	e.phoneRCS = loadPhoneRCS(ctx, d)
	e.settings = loadSettings(ctx, d)
	e.mu.Unlock()
	return e.Status(), nil
}

func (e *Engine) setImport(p api.ImportProgress) {
	e.mu.Lock()
	e.imp = p
	e.mu.Unlock()
	e.q.MarkDirty("status")
}

// opened returns the database, or an error for calls made before Open.
func (e *Engine) opened() (*db.DB, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.db == nil {
		return nil, api.Errorf(api.ErrNotOpen, "kMessage is still starting.")
	}
	return e.db, nil
}

// Shutdown stops everything and releases the data folder.
func (e *Engine) Shutdown() {
	e.policy.stop()
	e.cancel()
	e.mu.Lock()
	d, l := e.db, e.lock
	e.mu.Unlock()
	if d != nil && !e.readOnly {
		e.phone.OnEvent(func(gm.Event) {})
		e.phone.Disconnect()
	}
	e.wg.Wait()
	e.mu.Lock()
	e.db, e.lock = nil, nil
	e.mu.Unlock()
	d.Close()
	if l != nil {
		l.Release()
	}
}

// Status is the app's state apart from chats.
func (e *Engine) Status() api.Status {
	held := []api.Message{}
	if d, err := e.opened(); err == nil {
		held = e.held(e.ctx, d)
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	hist := e.hist.p
	if !e.hist.allowed && e.settings.DownloadHistory {
		hist.WaitingFor = e.hist.reason
	}
	return api.Status{
		Conn:           e.conn,
		HasSession:     e.phone.HasSession(),
		SignedOut:      e.signedOut,
		SessionStorage: e.phone.SessionStorage(),
		DataDir:        e.dir,
		Open:           e.db != nil,
		Import:         e.imp,
		History:        hist,
		Phone:          e.phoneRCS,
		UnreadChats:    e.unread,
		Update:         e.update,
		Held:           held,
		Rev:            e.q.Rev(),
	}
}

// Register connects the engine's calls to a Server.
func (e *Engine) Register(s *api.Server) {
	api.Handle(s, "open", e.Open)
	api.Handle(s, "status", func(context.Context, api.None) (api.Status, error) { return e.Status(), nil })
	api.Handle(s, "shutdown", func(context.Context, api.None) (api.None, error) { e.Shutdown(); return api.None{}, nil })
	api.Handle(s, "pair", e.pair)
	api.Handle(s, "unpair", e.unpair)
	api.Handle(s, "setPresence", e.setPresence)
	api.Handle(s, "userActivity", func(context.Context, api.None) (api.None, error) { e.policy.touch(); return api.None{}, nil })
	api.Handle(s, "wake", e.wake)
	api.Handle(s, "simulateSignOut", e.simulateSignOut)

	api.Handle(s, "chatList", e.chatList)
	api.Handle(s, "chat", e.chat)
	api.Handle(s, "refreshFolder", e.refreshFolderCall)
	api.Handle(s, "setPinned", e.setPinned)
	api.Handle(s, "movePin", e.movePin)
	api.Handle(s, "setRead", e.setRead)
	api.Handle(s, "setMuted", e.setMuted)
	api.Handle(s, "setArchived", e.setArchived)
	api.Handle(s, "setBlocked", e.setBlocked)
	api.Handle(s, "deleteChat", e.deleteChat)
	api.Handle(s, "renameGroup", e.renameGroup)

	api.Handle(s, "threadWindow", e.threadWindow)
	api.Handle(s, "threadChanges", e.threadChanges)
	api.Handle(s, "loadOlder", e.loadOlder)

	api.Handle(s, "draft", e.draft)
	api.Handle(s, "setDraft", e.setDraft)
	api.Handle(s, "sendText", e.sendText)
	api.Handle(s, "sendDraft", e.sendDraft)
	api.Handle(s, "retrySend", e.retrySend)
	api.Handle(s, "discardSend", e.discardSend)
	api.Handle(s, "sendNow", e.sendNow)
	api.Handle(s, "editScheduled", e.editScheduled)
	api.Handle(s, "notificationReply", e.notificationReply)
	api.Handle(s, "notificationMarkRead", e.notificationMarkRead)
	api.Handle(s, "effectsHandled", func(context.Context, api.AckParams) (api.None, error) { return api.None{}, nil })
	api.Handle(s, "settings", e.getSettings)
	api.Handle(s, "setSettings", e.setSettings)
	api.Handle(s, "uiPrefs", e.uiPrefs)
	api.Handle(s, "setUIPrefs", e.setUIPrefs)
	api.Handle(s, "setTyping", e.setTyping)
	api.Handle(s, "setConditions", e.setConditions)
	api.Handle(s, "checkForUpdate", e.checkForUpdate)
	api.Handle(s, "applyUpdate", e.applyUpdate)
	api.Handle(s, "mediaFile", e.mediaFile)
	api.Handle(s, "requestFullMedia", e.requestFullMedia)
	api.Handle(s, "addDraftFiles", e.addDraftFiles)
	api.Handle(s, "addDraftBytes", e.addDraftBytes)
	api.Handle(s, "removeDraftFiles", e.removeDraftFiles)
	api.Handle(s, "newVoicePath", e.newVoicePath)
	api.Handle(s, "forward", e.forward)
	api.Handle(s, "contacts", e.contacts)
	api.Handle(s, "startChat", e.startChat)
	api.Handle(s, "avatarFile", e.avatarFile)
	api.Handle(s, "search", e.search)
	api.Handle(s, "sharedItems", e.sharedItems)
	api.Handle(s, "react", e.react)
	api.Handle(s, "deleteMessage", e.deleteMessage)
}

// flight is a request in progress that later callers wait for instead of
// making their own.
type flight struct {
	done chan struct{}
	err  error
}

// once runs fn, unless a call with the same key is already running: then it
// waits for that one and returns its result.
func (e *Engine) once(key string, fn func() error) error {
	e.mu.Lock()
	if f := e.flights[key]; f != nil {
		e.mu.Unlock()
		<-f.done
		return f.err
	}
	f := &flight{done: make(chan struct{})}
	e.flights[key] = f
	e.mu.Unlock()
	defer func() {
		e.mu.Lock()
		delete(e.flights, key)
		e.mu.Unlock()
		close(f.done)
	}()
	f.err = fn()
	return f.err
}

// tick is a moment on the engine's own clock. A report from the phone is
// stamped with the tick at which it was asked for; a change the phone has
// carried out with the tick at which that was known. A report older than a
// change can then be told from one that is newer, whatever order they
// arrive in.
func (e *Engine) tick() int64 { return e.clock.Add(1) }

func (e *Engine) inFlight(key string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.flights[key] != nil
}

// req is the time one request to the phone may take.
func (e *Engine) req() (context.Context, context.CancelFunc) {
	return context.WithTimeout(e.ctx, 60*time.Second)
}

func (e *Engine) connected() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.conn == api.ConnConnected
}

// fail tells the user that something they asked for didn't happen.
func (e *Engine) fail(text string) {
	e.q.Effect(api.Effect{Type: api.EffectError, Text: text})
}

// simulateSignOut behaves as if Google had signed this device out (for
// trying out that state; debug builds of the app offer it).
func (e *Engine) simulateSignOut(context.Context, api.None) (api.None, error) {
	e.onPush(gm.Event{Kind: gm.EvState, State: gm.StateReauthRequired, Detail: "simulated", At: time.Now()})
	return api.None{}, nil
}

func (e *Engine) setPresence(_ context.Context, p api.PresenceParams) (api.None, error) {
	e.mu.Lock()
	was := e.presence
	e.presence = p
	e.mu.Unlock()
	if was.Foreground != p.Foreground {
		e.policy.setForeground(p.Foreground)
	}
	// A chat came on screen (opened, or the app came back to it): bring it
	// up to date and mark it read.
	if p.Foreground && p.VisibleConvID != "" && (!was.Foreground || was.VisibleConvID != p.VisibleConvID) {
		e.goSafely(func() { e.chatShown(p.VisibleConvID) })
	}
	return api.None{}, nil
}

// Idle reports whether no request to the phone is in progress (for tools
// that want to wait until the engine has caught up).
func (e *Engine) Idle() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return len(e.flights) == 0
}
