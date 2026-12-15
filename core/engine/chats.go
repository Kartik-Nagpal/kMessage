package engine

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

const (
	// recentChats is the short list asked for first: the phone answers it in
	// about a second, the full one in about three.
	recentChats = 25
	allChats    = 150
	folderPage  = 100
	folderMax   = 3000
	// maxLeftChecks bounds how many missing chats the phone is asked about
	// after one list.
	maxLeftChecks = 20
	typingFor     = 15 * time.Second
)

// refreshInbox reads the newest count inbox chats from the phone. Callers
// wanting the same list while one is on its way share it.
func (e *Engine) refreshInbox(count int) error {
	return e.once(fmt.Sprintf("inbox:%d", count), func() error {
		d, err := e.opened()
		if err != nil {
			return err
		}
		ctx, cancel := e.req()
		defer cancel()
		asOf := e.tick()
		page, err := e.phone.ListConversationsPage(ctx, gm.FolderInbox, count, nil)
		if err != nil {
			return err
		}
		if err := e.storeChats(d, asOf, page.Conversations); err != nil {
			return err
		}
		e.checkLeftInbox(d, page.Conversations)
		return nil
	})
}

// storeChats stores chats as the phone reported them in answer to a request
// made at asOf (see tick).
func (e *Engine) storeChats(d *db.DB, asOf int64, convs []*gm.Conversation) error {
	if len(convs) == 0 {
		return nil
	}
	wasUnread, err := d.UnreadIDs(e.ctx)
	if err != nil {
		return err
	}
	if err := d.UpsertConversations(e.ctx, asOf, convs...); err != nil {
		return err
	}
	for _, c := range convs {
		e.dismissIfRead(c, wasUnread[c.ID])
	}
	if _, err := d.UpdatePins(e.ctx, func(p *db.Pins) (bool, error) { return p.Merge(convs), nil }); err != nil {
		return err
	}
	e.chatsChanged()
	return nil
}

// chatsChanged tells the app to read its chat lists again (and the status,
// if the unread count moved).
func (e *Engine) chatsChanged() {
	scopes := []string{"chats"}
	if d, err := e.opened(); err == nil {
		if n, err := d.UnreadCount(e.ctx); err == nil {
			e.mu.Lock()
			if n != e.unread {
				e.unread = n
				scopes = append(scopes, "status")
			}
			e.mu.Unlock()
		}
	}
	e.q.MarkDirty(scopes...)
}

// checkLeftInbox looks for chats this device has in the inbox, recent enough
// to be in the list the phone just sent, yet missing from it. Such a chat
// was archived, blocked or deleted somewhere else and the update never got
// here. Once per chat and run.
func (e *Engine) checkLeftInbox(d *db.DB, listed []*gm.Conversation) {
	// Pinned chats may be listed out of order, so they don't say how far
	// back the list reaches.
	var oldest time.Time
	n := 0
	ids := map[string]bool{}
	for _, c := range listed {
		ids[c.ID] = true
		if c.Pinned {
			continue
		}
		if n == 0 || c.LastMessageAt.Before(oldest) {
			oldest = c.LastMessageAt
		}
		n++
	}
	if n < 2 {
		return
	}
	inbox, err := d.InboxNewerThan(e.ctx, oldest)
	if err != nil {
		return
	}
	var gone []string
	fresh := false
	e.mu.Lock()
	for _, id := range inbox {
		if ids[id] {
			continue
		}
		gone = append(gone, id)
		if !e.leftChecked[id] {
			e.leftChecked[id] = true
			fresh = true
		}
	}
	e.mu.Unlock()
	if fresh {
		e.goSafely(func() { e.settleLeft(d, gone) })
	}
}

// settleLeft finds out where chats missing from the inbox went: the archive
// is read again, and the phone is asked about any still unaccounted for.
func (e *Engine) settleLeft(d *db.DB, gone []string) {
	if err := e.refreshFolder(db.Archive); err != nil {
		return
	}
	asked := 0
	for _, id := range gone {
		c, err := d.Chat(e.ctx, id)
		if err != nil || c == nil || c.Archived || c.Blocked || c.Deleted {
			continue
		}
		if asked++; asked > maxLeftChecks {
			return
		}
		ctx, cancel := e.req()
		asOf := e.tick()
		conv, err := e.phone.FetchConversation(ctx, id)
		cancel()
		switch {
		case err != nil:
			e.log.Warn().Err(err).Str("chat", id).Msg("asking about a chat missing from the inbox failed")
		case conv == nil:
			// The phone has no such chat: it was deleted there.
			if err := d.MarkDeleted(e.ctx, id); err == nil {
				e.chatsChanged()
			}
		default:
			_ = e.storeChats(d, asOf, []*gm.Conversation{conv})
		}
	}
}

// refreshFolder pages through the archive or the spam folder.
func (e *Engine) refreshFolder(f db.Folder) error {
	folder := gm.FolderArchive
	if f == db.Spam {
		folder = gm.FolderSpam
	}
	err := e.once("folder:"+string(f), func() error {
		d, err := e.opened()
		if err != nil {
			return err
		}
		e.q.MarkDirty("chats") // the folder shows as loading
		var cursor *gm.Cursor
		for total := 0; total < folderMax; {
			ctx, cancel := e.req()
			asOf := e.tick()
			page, err := e.phone.ListConversationsPage(ctx, folder, folderPage, cursor)
			cancel()
			if err != nil {
				return err
			}
			if err := e.storeChats(d, asOf, page.Conversations); err != nil {
				return err
			}
			total += len(page.Conversations)
			if cursor = page.Next; cursor == nil || len(page.Conversations) == 0 {
				break
			}
		}
		return nil
	})
	e.q.MarkDirty("chats") // no longer loading
	return err
}

func (e *Engine) refreshFolderCall(_ context.Context, p api.FlagParams) (api.None, error) {
	if _, err := e.opened(); err != nil {
		return api.None{}, err
	}
	f := db.Archive
	if p.On {
		f = db.Spam
	}
	e.goSafely(func() {
		if err := e.refreshFolder(f); err != nil {
			e.log.Warn().Err(err).Str("folder", string(f)).Msg("reading a folder failed")
		}
	})
	return api.None{}, nil
}

// ---- what the phone pushes about chats ----

func (e *Engine) onConversation(c *gm.Conversation) {
	d, err := e.opened()
	if err != nil || c == nil || c.ID == "" {
		return
	}
	if c.Deleted {
		// Deleted on the phone: it leaves every list, and its pin with it.
		if err := d.UpsertConversations(e.ctx, e.tick(), c); err == nil {
			_ = d.MarkDeleted(e.ctx, c.ID)
		}
		e.chatsChanged()
		return
	}
	if err := e.storeChats(d, e.tick(), []*gm.Conversation{c}); err != nil {
		e.log.Warn().Err(err).Msg("storing a pushed chat failed")
	}
}

func (e *Engine) onTyping(t *gm.Typing) {
	if t == nil || t.ConversationID == "" {
		return
	}
	id := t.ConversationID
	e.mu.Lock()
	if t.Typing {
		e.typing[id] = time.Now().Add(typingFor)
	} else {
		delete(e.typing, id)
	}
	e.mu.Unlock()
	e.q.MarkDirty("chats")
	if t.Typing {
		// The phone doesn't always say when typing stopped.
		time.AfterFunc(typingFor+100*time.Millisecond, func() {
			e.mu.Lock()
			until, ok := e.typing[id]
			expired := ok && !time.Now().Before(until)
			if expired {
				delete(e.typing, id)
			}
			e.mu.Unlock()
			if expired {
				e.q.MarkDirty("chats")
			}
		})
	}
}

func (e *Engine) isTyping(id string, now time.Time) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	until, ok := e.typing[id]
	return ok && now.Before(until)
}

// ---- the phone's own settings ----

type phoneRCS struct {
	HasRCS               bool `json:"hasRcs"`
	SendReadReceipts     bool `json:"sendReadReceipts"`
	ShowTypingIndicators bool `json:"showTypingIndicators"`
}

func loadPhoneRCS(ctx context.Context, d *db.DB) *api.PhoneSettings {
	raw, ok, _ := d.KV(ctx, "phone_rcs")
	var s phoneRCS
	if !ok || json.Unmarshal([]byte(raw), &s) != nil || !s.HasRCS {
		return nil
	}
	return &api.PhoneSettings{SendReadReceipts: s.SendReadReceipts, ShowTypingIndicators: s.ShowTypingIndicators}
}

func (e *Engine) onSettings(s *gm.Settings) {
	d, err := e.opened()
	if err != nil || s == nil || !s.HasRCS {
		return
	}
	next := api.PhoneSettings{SendReadReceipts: s.SendReadReceipts, ShowTypingIndicators: s.ShowTypingIndicators}
	e.mu.Lock()
	same := e.phoneRCS != nil && *e.phoneRCS == next
	e.phoneRCS = &next
	e.mu.Unlock()
	if same {
		return
	}
	raw, _ := json.Marshal(phoneRCS{HasRCS: true, SendReadReceipts: next.SendReadReceipts, ShowTypingIndicators: next.ShowTypingIndicators})
	_ = d.SetKV(e.ctx, "phone_rcs", string(raw))
	e.q.MarkDirty("status")
}

// ---- reading ----

func draftPreview(c *db.Chat) string {
	if text := strings.Join(strings.Fields(c.Draft), " "); text != "" {
		return text
	}
	switch c.DraftFiles {
	case 0:
		return ""
	case 1:
		return "1 attachment"
	}
	return fmt.Sprintf("%d attachments", c.DraftFiles)
}

// photoKey names the picture shown for a chat: the group's own, or the other
// person's contact photo. Empty means initials only.
func photoKey(c *db.Chat) string {
	if c.IsGroup {
		if c.GroupAvatarURL != "" {
			return "g:" + c.ID
		}
		return ""
	}
	for _, p := range c.Participants {
		if !p.IsMe && p.IsVisible && p.ID != "" {
			return p.ID
		}
	}
	return ""
}

func (e *Engine) toChat(c *db.Chat, now time.Time) api.Chat {
	out := api.Chat{
		ID: c.ID, Name: c.Name, IsGroup: c.IsGroup, IsRCS: c.IsRCS, Unread: c.Unread, Muted: c.Muted, Pinned: c.Pin >= 0,
		Archived: c.Archived, Blocked: c.Blocked, ReadOnly: c.ReadOnly, LastMessageAt: c.LastMessageAt,
		LastMessageID: c.LastMessageID, Preview: c.Preview, PreviewFromMe: c.PreviewFromMe, DraftPreview: draftPreview(c),
		Typing: e.isTyping(c.ID, now), AvatarColor: c.AvatarColor, PhotoKey: photoKey(c),
		Participants: make([]api.Participant, 0, len(c.Participants)),
	}
	for _, p := range c.Participants {
		out.Participants = append(out.Participants, api.Participant{
			ID: p.ID, Name: p.Name, FullName: p.FullName, Number: p.Number, IsMe: p.IsMe, Color: p.Color, Hidden: !p.IsVisible,
		})
	}
	return out
}

func (e *Engine) chatList(ctx context.Context, p api.ChatListParams) (api.ChatList, error) {
	d, err := e.opened()
	if err != nil {
		return api.ChatList{}, err
	}
	f := db.Folder(p.Folder)
	switch f {
	case "":
		f = db.Inbox
	case db.Inbox, db.Archive, db.Spam:
	default:
		return api.ChatList{}, api.Errorf(api.ErrInvalid, "no such folder: %s", p.Folder)
	}
	out := api.ChatList{Folder: api.Folder(f), Pinned: []api.Chat{}, Chats: []api.Chat{}, Rev: e.q.Rev()}
	now := time.Now()
	rows, err := d.ChatList(ctx, f)
	if err != nil {
		return out, err
	}
	for i := range rows {
		out.Chats = append(out.Chats, e.toChat(&rows[i], now))
	}
	if f != db.Inbox {
		out.Loading = e.inFlight("folder:" + string(f))
		return out, nil
	}
	pinned, err := d.PinnedChats(ctx)
	if err != nil {
		return out, err
	}
	for i := range pinned {
		out.Pinned = append(out.Pinned, e.toChat(&pinned[i], now))
	}
	// Only an empty inbox is "loading": cached chats show while the phone answers.
	out.Loading = len(rows)+len(pinned) == 0 && (e.inFlight(fmt.Sprintf("inbox:%d", recentChats)) || e.inFlight(fmt.Sprintf("inbox:%d", allChats)))
	return out, nil
}

func (e *Engine) chat(ctx context.Context, p api.ConvParams) (api.ChatResult, error) {
	d, err := e.opened()
	if err != nil {
		return api.ChatResult{}, err
	}
	c, err := d.Chat(ctx, p.ConvID)
	if err != nil || c == nil || c.Deleted {
		return api.ChatResult{}, err
	}
	chat := e.toChat(c, time.Now())
	return api.ChatResult{Chat: &chat}, nil
}

// known returns a chat the user can act on, or a not-found error.
func (e *Engine) known(ctx context.Context, id string) (*db.DB, *db.Chat, error) {
	d, err := e.opened()
	if err != nil {
		return nil, nil, err
	}
	c, err := d.Chat(ctx, id)
	if err != nil {
		return nil, nil, err
	}
	if c == nil || c.Deleted {
		return nil, nil, api.Errorf(api.ErrNotFound, "That conversation no longer exists.")
	}
	return d, c, nil
}

// ---- pins ----

func (e *Engine) setPinned(ctx context.Context, p api.FlagParams) (api.None, error) {
	d, c, err := e.known(ctx, p.ConvID)
	if err != nil {
		return api.None{}, err
	}
	changed, err := d.UpdatePins(ctx, func(pins *db.Pins) (bool, error) {
		if !p.On {
			if !pins.Remove(c.ID) {
				return false, nil
			}
			delete(pins.LocalOnly, c.ID)
			if c.Pinned {
				pins.LocalUnpin[c.ID] = true // the phone still has it pinned
			}
			return true, nil
		}
		if pins.Has(c.ID) {
			return false, nil
		}
		if len(pins.Order) >= db.MaxPins {
			return false, api.Errorf(api.ErrLimit, "You can pin up to %d conversations.", db.MaxPins)
		}
		delete(pins.LocalUnpin, c.ID)
		pins.Order = append(pins.Order, c.ID)
		if !c.Pinned {
			pins.LocalOnly[c.ID] = true // the phone can't be told
		}
		return true, nil
	})
	if changed {
		e.q.MarkDirty("chats")
	}
	return api.None{}, err
}

func (e *Engine) movePin(ctx context.Context, p api.MovePinParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	changed, err := d.UpdatePins(ctx, func(pins *db.Pins) (bool, error) {
		if !pins.Remove(p.ConvID) {
			return false, nil
		}
		to := min(max(p.ToIndex, 0), len(pins.Order))
		pins.Order = append(pins.Order[:to:to], append([]string{p.ConvID}, pins.Order[to:]...)...)
		return true, nil
	})
	if changed {
		e.q.MarkDirty("chats")
	}
	return api.None{}, err
}

func (e *Engine) dropPin(ctx context.Context, d *db.DB, id string) {
	_, _ = d.UpdatePins(ctx, func(pins *db.Pins) (bool, error) {
		was := pins.Remove(id) || pins.LocalUnpin[id]
		delete(pins.LocalOnly, id)
		delete(pins.LocalUnpin, id)
		return was, nil
	})
}

// ---- renaming ----

func (e *Engine) renameGroup(ctx context.Context, p api.RenameParams) (api.None, error) {
	d, c, err := e.known(ctx, p.ConvID)
	if err != nil {
		return api.None{}, err
	}
	name := strings.TrimSpace(p.Name)
	if name == "" || name == c.Name {
		return api.None{}, nil
	}
	if err := e.phone.RenameGroup(ctx, c.ID, name); err != nil {
		return api.None{}, api.Errorf(api.ErrRefused, "The group couldn't be renamed. (%v)", err)
	}
	// Stored here too: the phone's own update may not arrive.
	if err := d.SetName(ctx, c.ID, name); err != nil {
		return api.None{}, err
	}
	e.q.MarkDirty("chats")
	return api.None{}, nil
}
