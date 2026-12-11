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
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
	"kmessage/core/importer"
	"kmessage/core/lock"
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
}

// Engine is one running kMessage on one data folder.
type Engine struct {
	dir     string
	phone   gm.Client
	q       *api.Queue
	log     zerolog.Logger
	desktop bool
	policy  *slotPolicy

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
}

// New makes an Engine. Nothing happens until Open.
func New(o Options) *Engine {
	ctx, cancel := context.WithCancel(context.Background())
	e := &Engine{
		dir: o.Dir, phone: o.Phone, q: o.Queue, log: o.Log, desktop: o.Desktop,
		ctx: ctx, cancel: cancel, conn: api.ConnDisconnected, inboxSignal: make(chan struct{}, 1),
	}
	e.policy = newSlotPolicy(o.Desktop, func() { e.goSafely(func() { _ = e.reclaim(e.ctx) }) })
	// On a phone "on screen" is reported by the app; a computer counts as
	// present until told otherwise.
	e.policy.foreground = o.Desktop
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
	if max, err := d.MaxRev(ctx); err == nil {
		e.q.SetRev(max)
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
	_, err = os.Stat(e.signedOutMarker())
	e.signedOut = err == nil
	e.mu.Unlock()

	e.phone.OnEvent(e.onPush)
	e.goSafely(e.loop)
	if e.phone.HasSession() {
		e.goSafely(func() { e.connect() })
	}
	e.q.MarkDirty("status", "chats")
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
	if d != nil {
		e.phone.OnEvent(func(gm.Event) {})
		e.phone.Disconnect()
	}
	e.wg.Wait()
	e.mu.Lock()
	e.db, e.lock = nil, nil
	e.mu.Unlock()
	d.Close()
	l.Release()
}

// Status is the app's state apart from chats.
func (e *Engine) Status() api.Status {
	e.mu.Lock()
	defer e.mu.Unlock()
	return api.Status{
		Conn:           e.conn,
		HasSession:     e.phone.HasSession(),
		SignedOut:      e.signedOut,
		SessionStorage: e.phone.SessionStorage(),
		DataDir:        e.dir,
		Open:           e.db != nil,
		Import:         e.imp,
		History:        api.HistoryProgress{Phase: api.HistoryIdle},
		Held:           []api.Message{},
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
}

func (e *Engine) setPresence(_ context.Context, p api.PresenceParams) (api.None, error) {
	e.mu.Lock()
	was := e.presence
	e.presence = p
	e.mu.Unlock()
	if was.Foreground != p.Foreground {
		e.policy.setForeground(p.Foreground)
	}
	return api.None{}, nil
}
