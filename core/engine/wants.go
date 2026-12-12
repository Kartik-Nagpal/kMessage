package engine

import (
	"context"
	"fmt"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
)

// Changes the user makes to a chat (hide alerts, mark unread, archive,
// block, delete) follow one path:
//
//  1. The change is written down and shows at once.
//  2. The phone is asked, now or when the connection is back.
//  3. If the phone did it, the chat's stored copy takes the change, and no
//     report asked for before that moment can undo it, however late it
//     arrives (lists take a second or more to come back). Reports asked for
//     afterwards are the phone's word, as always.
//  4. If the phone refused, the change is undone and the user is told.
//
// The phone answers "success" to requests it doesn't act on, so the
// connection layer reads the chat back before calling a request done.

// slotWait is how long an action waits for this device to become the
// active one when another holds the phone's attention.
const slotWait = 8 * time.Second

func ptr(b bool) *bool { return &b }

func (e *Engine) want(ctx context.Context, convID string, w db.Want) error {
	d, _, err := e.known(ctx, convID)
	if err != nil {
		return err
	}
	e.mu.Lock()
	e.wantSeq = max(e.wantSeq+1, time.Now().UnixMicro())
	since := e.wantSeq
	e.mu.Unlock()
	if err := d.SetWant(ctx, convID, w, since); err != nil {
		return err
	}
	e.chatsChanged()
	e.signalWants()
	return nil
}

func (e *Engine) signalWants() {
	select {
	case e.wantSignal <- struct{}{}:
	default:
	}
}

func (e *Engine) wantLoop() {
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-e.wantSignal:
		}
		e.flushWants()
	}
}

// flushWants asks the phone for every change it hasn't been asked for.
func (e *Engine) flushWants() {
	d, err := e.opened()
	if err != nil || e.guest {
		return
	}
	for e.ctx.Err() == nil {
		pending, err := d.PendingWants(e.ctx)
		if err != nil || len(pending) == 0 {
			return
		}
		// Like a send, an action takes the phone's attention first.
		if !e.ensureActive(e.ctx, slotWait) || !e.connected() {
			return // asked again when the connection is back
		}
		for _, p := range pending {
			what, err := e.sendWant(d, p)
			switch {
			case err == nil:
				_, _ = d.WantApplied(e.ctx, p.ConvID, p.Since, e.tick())
			case !e.connected():
				return
			default:
				e.log.Warn().Err(err).Str("chat", p.ConvID).Str("action", what).Msg("the phone refused a change")
				_ = d.ClearWants(e.ctx, p.ConvID, p.Since)
				e.fail(fmt.Sprintf("Couldn't %s the conversation. (%v)", what, err))
			}
			e.chatsChanged()
		}
	}
}

// sendWant makes the requests for one chat's changes. On failure it says
// which action failed.
func (e *Engine) sendWant(d *db.DB, p db.PendingWant) (what string, err error) {
	ctx, cancel := e.req()
	defer cancel()
	id := p.ConvID
	if p.Deleted != nil && *p.Deleted {
		return "delete", e.phone.DeleteConversation(ctx, id)
	}
	if p.Blocked != nil {
		e.mu.Lock()
		report := e.report[id]
		delete(e.report, id)
		e.mu.Unlock()
		what = "unblock"
		if *p.Blocked {
			what = "block"
		}
		if err := e.phone.SetBlocked(ctx, id, *p.Blocked, report && *p.Blocked); err != nil {
			return what, err
		}
	}
	if p.Archived != nil {
		what = "unarchive"
		if *p.Archived {
			what = "archive"
		}
		if err := e.phone.SetArchived(ctx, id, *p.Archived); err != nil {
			return what, err
		}
	}
	if p.Muted != nil {
		what = "show alerts for"
		if *p.Muted {
			what = "hide alerts for"
		}
		if err := e.phone.SetMuted(ctx, id, *p.Muted); err != nil {
			return what, err
		}
	}
	if p.Unread != nil {
		if *p.Unread {
			return "mark unread", e.phone.MarkUnread(ctx, id)
		}
		c, err := d.Conversation(ctx, id)
		if err != nil || c == nil || c.LastMessageID == "" {
			return "mark read", err
		}
		return "mark read", e.phone.MarkRead(ctx, id, c.LastMessageID)
	}
	return what, nil
}

// ---- the calls ----

func (e *Engine) setMuted(ctx context.Context, p api.FlagParams) (api.None, error) {
	return api.None{}, e.want(ctx, p.ConvID, db.Want{Muted: ptr(p.On)})
}

func (e *Engine) setArchived(ctx context.Context, p api.FlagParams) (api.None, error) {
	return api.None{}, e.want(ctx, p.ConvID, db.Want{Archived: ptr(p.On)})
}

// setRead: On means read.
func (e *Engine) setRead(ctx context.Context, p api.FlagParams) (api.None, error) {
	_, c, err := e.known(ctx, p.ConvID)
	if err == nil && p.On {
		e.dismiss(p.ConvID)
	}
	if err != nil || c.Unread != p.On {
		return api.None{}, err // already so
	}
	return api.None{}, e.want(ctx, p.ConvID, db.Want{Unread: ptr(!p.On)})
}

func (e *Engine) setBlocked(ctx context.Context, p api.BlockParams) (api.None, error) {
	e.mu.Lock()
	e.report[p.ConvID] = p.Report
	e.mu.Unlock()
	if err := e.want(ctx, p.ConvID, db.Want{Blocked: ptr(p.Blocked)}); err != nil {
		return api.None{}, err
	}
	if d, err := e.opened(); err == nil && p.Blocked {
		e.dropPin(ctx, d, p.ConvID)
		e.q.MarkDirty("chats")
	}
	return api.None{}, nil
}

func (e *Engine) deleteChat(ctx context.Context, p api.ConvParams) (api.None, error) {
	if err := e.want(ctx, p.ConvID, db.Want{Deleted: ptr(true)}); err != nil {
		return api.None{}, err
	}
	if d, err := e.opened(); err == nil {
		e.dropPin(ctx, d, p.ConvID)
		e.q.MarkDirty("chats")
	}
	return api.None{}, nil
}
