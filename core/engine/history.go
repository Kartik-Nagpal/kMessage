package engine

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

// The background history download, which is what makes search work.
//
// Google Messages has no search on its servers, so every message has to
// come from the phone, a page at a time. How far each chat has got is
// stored, so a run continues where the last one stopped.
//
// Each run:
//  1. lists every inbox and archive chat;
//  2. catches up the top of chats that got messages since they were last
//     looked at (or what arrived while kMessage was closed would be missing
//     from search once a chat was "done");
//  3. a shallow pass: the newest few pages of every chat, most recent chat
//     first, so search is useful early;
//  4. a deep pass: the rest of each chat.
//
// One request at a time with a pause between pages, and never while
// something the user is waiting for is in progress. It waits while the
// connection is down, and failures are retried quietly.
const (
	historyPage    = 50
	historyPause   = 300 * time.Millisecond
	historyShallow = 4 // pages per chat in the shallow pass
	historyListMax = 5000
	// emptyRecheck: the phone reports no message total, so an empty page
	// right after a full one is the only sign of the end. It is asked for
	// once more before it is believed (a false end would cut search and
	// scrolling short for good).
	emptyRecheck    = 3 * time.Second
	historyOffline  = 2 * time.Second // how often to look whether the connection is back
	historyYield    = 100 * time.Millisecond
	historyLogFirst = 20 // pages logged one by one at the start of a run
)

var historyRetries = []time.Duration{5 * time.Second, 15 * time.Second, 60 * time.Second}

var errHistoryStopped = errors.New("history download stopped")

// historyState is the download's state (under Engine.mu).
type historyState struct {
	running, stop, restart bool
	allowed                bool   // the device is in a state to download (see setConditions)
	reason                 string // why not, for the settings page
	p                      api.HistoryProgress
	pages, fetched         int
	began                  time.Time
}

func (e *Engine) historyLog(format string, args ...any) {
	line := fmt.Sprintf(format, args...)
	e.log.Debug().Str("component", "history").Msg(line)
	f, err := os.OpenFile(filepath.Join(e.dir, "backfill.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	// Counts and timings only, never content.
	fmt.Fprintf(f, "%s %s\n", time.Now().Format(time.RFC3339Nano), line)
}

// setConditions: the app says whether the device is in a state to download
// history (on Android: on Wi-Fi and charging).
func (e *Engine) setConditions(_ context.Context, p api.ConditionsParams) (api.None, error) {
	e.mu.Lock()
	e.hist.allowed, e.hist.reason = p.HistoryAllowed, p.Reason
	e.mu.Unlock()
	if p.HistoryAllowed {
		e.maybeStartHistory()
	} else {
		e.stopHistory()
	}
	e.q.MarkDirty("progress", "status")
	return api.None{}, nil
}

// maybeStartHistory starts a run if history is wanted, allowed and possible.
func (e *Engine) maybeStartHistory() {
	if e.noHist || e.guest || e.offline || !e.phone.HasSession() {
		return
	}
	e.mu.Lock()
	want := e.settings.DownloadHistory && e.hist.allowed && e.conn == api.ConnConnected && e.db != nil
	start := false
	switch {
	case !want:
	case e.hist.running:
		if e.hist.stop {
			e.hist.restart = true // switched off and on again before the run noticed
		}
	default:
		e.hist.running, e.hist.stop, e.hist.pages, e.hist.fetched, e.hist.began = true, false, 0, 0, time.Now()
		start = true
	}
	e.mu.Unlock()
	if start {
		e.goSafely(e.historyRun)
	}
}

// stopHistory stops the run after the request that is out.
func (e *Engine) stopHistory() {
	e.mu.Lock()
	e.hist.stop, e.hist.restart = true, false
	e.mu.Unlock()
}

func (e *Engine) historyStopped() bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.hist.stop || e.ctx.Err() != nil
}

func (e *Engine) setPhase(p api.HistoryPhase) {
	e.mu.Lock()
	e.hist.p.Phase = p
	e.mu.Unlock()
	e.q.MarkDirty("progress", "status")
}

func (e *Engine) historyRun() {
	d, err := e.opened()
	if err == nil {
		err = e.historyPass(d)
	}
	e.mu.Lock()
	stopped := e.hist.stop
	e.hist.running = false
	e.hist.p.Phase = api.HistoryIdle
	if stopped {
		e.hist.p.Phase = api.HistoryPaused
	} else if err == nil {
		now := time.Now()
		e.hist.p.LastCompleted = &now
	}
	restart := e.hist.restart
	e.hist.restart = false
	p, pages, fetched, began := e.hist.p, e.hist.pages, e.hist.fetched, e.hist.began
	e.mu.Unlock()
	if err != nil && !errors.Is(err, errHistoryStopped) {
		e.historyLog("run failed: %T", err)
	}
	if err == nil && !stopped && d != nil {
		_ = d.SetKV(e.ctx, "history_completed_at", fmt.Sprint(time.Now().UnixMicro()))
	}
	e.historyLog("run end: pages=%d messages=%d secs=%d chats=%d/%d stored=%d", pages, fetched, int(time.Since(began).Seconds()),
		p.ChatsDone, p.ChatsTotal, p.MessagesStored)
	e.q.MarkDirty("progress", "status")
	if restart {
		e.maybeStartHistory()
	}
}

// historyCall makes one request for the download: when nothing the user
// waits for is in progress, waiting for a connection, retrying with pauses.
func (e *Engine) historyCall(fn func(ctx context.Context) error) error {
	sleep := func(d time.Duration) bool {
		select {
		case <-e.ctx.Done():
			return false
		case <-time.After(d):
			return true
		}
	}
	for attempt := 0; ; attempt++ {
		for {
			if e.historyStopped() {
				return errHistoryStopped
			}
			if !e.connected() {
				if !sleep(historyOffline) {
					return errHistoryStopped
				}
				continue
			}
			if e.Idle() {
				break
			}
			if !sleep(historyYield) { // lists, an opened chat and sends go first
				return errHistoryStopped
			}
		}
		ctx, cancel := e.req()
		err := fn(ctx)
		cancel()
		if err == nil {
			return nil
		}
		if attempt >= len(historyRetries) {
			return err
		}
		e.historyLog("request failed (attempt %d)", attempt+1)
		if !sleep(historyRetries[attempt]) {
			return errHistoryStopped
		}
	}
}

func (e *Engine) historyPass(d *db.DB) error {
	e.setPhase(api.HistoryListing)
	var convs []*gm.Conversation
	for _, folder := range []gm.Folder{gm.FolderInbox, gm.FolderArchive} {
		list, err := e.historyList(d, folder)
		if err != nil {
			return err
		}
		convs = append(convs, list...)
	}
	convs = slices.DeleteFunc(convs, func(c *gm.Conversation) bool { return c.Deleted })
	slices.SortStableFunc(convs, func(a, b *gm.Conversation) int { return b.LastMessageAt.Compare(a.LastMessageAt) })
	rows, err := d.SyncStates(e.ctx)
	if err != nil {
		return err
	}
	counts := func() {
		done := 0
		for _, c := range convs {
			if r := rows[c.ID]; r != nil && r.Done {
				done++
			}
		}
		stored, _ := d.MessageCount(e.ctx)
		e.mu.Lock()
		e.hist.p.ChatsTotal, e.hist.p.ChatsDone, e.hist.p.MessagesStored = len(convs), done, stored
		e.mu.Unlock()
		e.q.MarkDirty("progress", "status")
	}
	counts()
	// A chat that keeps failing is skipped for this run, not fatal.
	perChat := func(err error) error {
		if err != nil && !errors.Is(err, errHistoryStopped) {
			e.historyLog("skipping a chat this run")
			return nil
		}
		return err
	}

	e.setPhase(api.HistoryCatchingUp)
	for _, c := range convs {
		if r := rows[c.ID]; r != nil && c.LastMessageAt.UnixMicro() > r.HeadTs {
			if err := perChat(e.historyHead(d, r, c)); err != nil {
				return err
			}
		}
	}
	e.setPhase(api.HistoryRecent)
	for _, c := range convs {
		if rows[c.ID] == nil {
			r := &db.Sync{ConvID: c.ID}
			rows[c.ID] = r
			if err := perChat(e.historyTail(d, r, historyShallow, c)); err != nil {
				return err
			}
			counts()
		}
	}
	e.setPhase(api.HistoryFull)
	for _, c := range convs {
		if r := rows[c.ID]; !r.Done {
			if err := perChat(e.historyTail(d, r, 0, nil)); err != nil {
				return err
			}
			counts()
		}
	}
	return nil
}

func (e *Engine) historyList(d *db.DB, folder gm.Folder) ([]*gm.Conversation, error) {
	var out []*gm.Conversation
	var cursor *gm.Cursor
	for len(out) < historyListMax {
		var page *gm.ConversationPage
		var asOf int64
		err := e.historyCall(func(ctx context.Context) (err error) {
			asOf = e.tick()
			page, err = e.phone.ListConversationsPage(ctx, folder, folderPage, cursor)
			return err
		})
		if err != nil {
			return nil, err
		}
		if err := e.storeChats(d, asOf, page.Conversations); err != nil {
			return nil, err
		}
		out = append(out, page.Conversations...)
		if cursor = page.Next; cursor == nil || len(page.Conversations) == 0 {
			break
		}
	}
	return out, nil
}

// historyFetch reads one page of a chat and stores it.
func (e *Engine) historyFetch(d *db.DB, convID string, cursor *gm.Cursor) (*gm.MessagePage, error) {
	var page *gm.MessagePage
	began := time.Now()
	err := e.historyCall(func(ctx context.Context) (err error) {
		page, err = e.phone.FetchMessages(ctx, convID, historyPage, cursor)
		return err
	})
	if err != nil {
		return nil, err
	}
	if err := e.storeMessages(d, page.Messages...); err != nil {
		return nil, err
	}
	e.mu.Lock()
	e.hist.pages++
	e.hist.fetched += len(page.Messages)
	n := e.hist.pages
	e.mu.Unlock()
	if n <= historyLogFirst || n%50 == 0 {
		e.historyLog("page %d: requested=%d got=%d ms=%d total=%d more=%v", n, historyPage, len(page.Messages),
			time.Since(began).Milliseconds(), page.Total, page.Next != nil)
	}
	select {
	case <-e.ctx.Done():
		return nil, errHistoryStopped
	case <-time.After(historyPause):
	}
	return page, nil
}

func newestTs(msgs []*gm.Message) int64 {
	var out int64
	for _, m := range msgs {
		out = max(out, m.Timestamp.UnixMicro())
	}
	return out
}

// historyTail pages older messages from where the chat got to (or from its
// newest message, for a chat not touched yet) until its start or maxPages
// (0: no limit).
func (e *Engine) historyTail(d *db.DB, r *db.Sync, maxPages int, conv *gm.Conversation) error {
	lastFull := r.TailID != "" // continuing partway through
	for pages := 0; !r.Done && (maxPages == 0 || pages < maxPages); pages++ {
		first := r.TailID == ""
		var cursor *gm.Cursor
		if !first {
			cursor = &gm.Cursor{LastItemID: r.TailID, LastItemTimestamp: r.TailTs}
		}
		page, err := e.historyFetch(d, r.ConvID, cursor)
		if err != nil {
			return err
		}
		if !first && len(page.Messages) == 0 && lastFull {
			e.historyLog("empty page after a full one; re-checking")
			select {
			case <-e.ctx.Done():
				return errHistoryStopped
			case <-time.After(emptyRecheck):
			}
			if page, err = e.historyFetch(d, r.ConvID, cursor); err != nil {
				return err
			}
		}
		lastFull = len(page.Messages) >= historyPage
		// A chat's time can be later than its newest message (a reaction, a
		// status change, an empty chat); counting it as seen keeps the
		// catch-up from fetching the chat again on every run.
		if first {
			r.HeadTs = newestTs(page.Messages)
			if conv != nil {
				r.HeadTs = max(r.HeadTs, conv.LastMessageAt.UnixMicro())
			}
		}
		r.Fetched += int64(len(page.Messages))
		if page.Next == nil {
			r.Done, r.TailID, r.TailTs = true, "", 0
		} else {
			r.TailID, r.TailTs = page.Next.LastItemID, page.Next.LastItemTimestamp
		}
		if err := d.SaveSync(e.ctx, r); err != nil {
			return err
		}
		if r.Done {
			e.historyLog("chat complete: fetched=%d", r.Fetched)
		}
	}
	return nil
}

// historyHead pages from a chat's newest message down to the last one seen
// at its top.
func (e *Engine) historyHead(d *db.DB, r *db.Sync, conv *gm.Conversation) error {
	var cursor *gm.Cursor
	newest := max(r.HeadTs, conv.LastMessageAt.UnixMicro())
	for {
		page, err := e.historyFetch(d, r.ConvID, cursor)
		if err != nil {
			return err
		}
		if len(page.Messages) == 0 {
			break
		}
		newest = max(newest, newestTs(page.Messages))
		oldest := page.Messages[0].Timestamp.UnixMicro()
		for _, m := range page.Messages {
			oldest = min(oldest, m.Timestamp.UnixMicro())
		}
		if oldest <= r.HeadTs || page.Next == nil {
			break
		}
		cursor = page.Next
	}
	r.HeadTs = newest
	return d.SaveSync(e.ctx, r)
}
