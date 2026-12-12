package api

import (
	"sort"
	"sync"
	"time"
)

// Queue holds what the engine has to tell the app until the app asks for it.
//
// Changes ("this chat is dirty") are kept as a set, not a list: a thousand
// changes to one chat while the UI is busy are one entry, so the queue cannot
// grow without bound and nothing is ever dropped. Effects and results of long
// calls are few and must each arrive, so those are kept in order.
type Queue struct {
	mu     sync.Mutex
	wake   chan struct{}
	dirty  map[string]struct{}
	rev    int64
	events []Event
	seq    int64
}

// NewQueue makes an empty Queue.
func NewQueue() *Queue {
	return &Queue{wake: make(chan struct{}, 1), dirty: map[string]struct{}{}}
}

func (q *Queue) signal() {
	select {
	case q.wake <- struct{}{}:
	default:
	}
}

// MarkDirty notes that the scopes changed and returns the new revision.
func (q *Queue) MarkDirty(scopes ...string) int64 {
	q.mu.Lock()
	q.rev++
	rev := q.rev
	for _, s := range scopes {
		q.dirty[s] = struct{}{}
	}
	q.mu.Unlock()
	q.signal()
	return rev
}

// SetRev moves the revision counter forward to at least rev (continuing
// after a restart from what the database holds).
func (q *Queue) SetRev(rev int64) {
	q.mu.Lock()
	if rev > q.rev {
		q.rev = rev
	}
	q.mu.Unlock()
}

// Rev is the current revision: it grows with every change.
func (q *Queue) Rev() int64 {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.rev
}

// Effect queues something the app must do and returns its number.
func (q *Queue) Effect(e Effect) int64 {
	q.mu.Lock()
	q.seq++
	e.Seq = q.seq
	q.events = append(q.events, Event{Effect: &e})
	seq := q.seq
	q.mu.Unlock()
	q.signal()
	return seq
}

// LastEffect is the number of the newest effect queued so far.
func (q *Queue) LastEffect() int64 {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.seq
}

// Push queues an event as is (the result of a long call).
func (q *Queue) Push(e Event) {
	q.mu.Lock()
	q.events = append(q.events, e)
	q.mu.Unlock()
	q.signal()
}

// Next returns the next thing for the app, waiting up to timeout for one.
// Ordered events come first; then all pending changes as a single Dirty.
func (q *Queue) Next(timeout time.Duration) (Event, bool) {
	deadline := time.NewTimer(timeout)
	defer deadline.Stop()
	for {
		q.mu.Lock()
		if len(q.events) > 0 {
			e := q.events[0]
			q.events = q.events[1:]
			more := len(q.events) > 0 || len(q.dirty) > 0
			q.mu.Unlock()
			if more {
				q.signal()
			}
			return e, true
		}
		if len(q.dirty) > 0 {
			d := &Dirty{Rev: q.rev}
			for s := range q.dirty {
				d.Scopes = append(d.Scopes, s)
			}
			sort.Strings(d.Scopes)
			q.dirty = map[string]struct{}{}
			q.mu.Unlock()
			return Event{Dirty: d}, true
		}
		q.mu.Unlock()
		select {
		case <-q.wake:
		case <-deadline.C:
			return Event{}, false
		}
	}
}
