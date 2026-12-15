package engine

import (
	"context"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

const (
	contactsMaxAge = 24 * time.Hour
	// Contact and group pictures: asked for in batches, each at most daily;
	// after a failure (usually the phone not answering) not for a while.
	avatarMaxAge   = 24 * time.Hour
	avatarBackoff  = 10 * time.Minute
	avatarDebounce = 300 * time.Millisecond
	avatarBatch    = 50
	searchChats    = 20
	searchDefault  = 200
)

var notDigit = regexp.MustCompile(`[^0-9]`)

// numberKey reduces a phone number to what two spellings of it share: its
// digits, the last ten if there are more, so +1 (555) 123-4567 and
// 5551234567 are the same person.
func numberKey(number string) string {
	digits := notDigit.ReplaceAllString(number, "")
	if len(digits) > 10 {
		return digits[len(digits)-10:]
	}
	return digits
}

// ---- contacts ----

// people is everyone a new message can go to: those in existing chats (most
// recently messaged first), then the phone's contacts, one entry per number.
func (e *Engine) people(ctx context.Context, d *db.DB) (all, top []api.Contact, err error) {
	seen := map[string]bool{}
	add := func(c api.Contact) {
		if key := numberKey(c.Number); c.Number != "" && key != "" && !seen[key] {
			seen[key] = true
			all = append(all, c)
		}
	}
	chats, err := d.AllChats(ctx)
	if err != nil {
		return nil, nil, err
	}
	for _, c := range chats {
		if c.Blocked {
			continue
		}
		for _, p := range c.Participants {
			if !p.IsMe && p.Number != "" {
				name := p.FullName
				if name == "" {
					name = p.Number
				}
				add(api.Contact{Name: name, Number: p.Number, ParticipantID: p.ID, Color: p.Color})
			}
		}
	}
	phone, frequent, err := d.Contacts(ctx)
	if err != nil {
		return nil, nil, err
	}
	for _, c := range phone {
		add(api.Contact{Name: c.Name, Number: c.Number, ParticipantID: c.ParticipantID, Color: c.Color})
	}
	for _, c := range frequent {
		top = append(top, api.Contact{Name: c.Name, Number: c.Number, ParticipantID: c.ParticipantID, Color: c.Color})
	}
	if len(top) == 0 {
		top = all[:min(8, len(all))]
	}
	return all, top, nil
}

func (e *Engine) contacts(ctx context.Context, p api.ContactsParams) (api.ContactsResult, error) {
	d, err := e.opened()
	if err != nil {
		return api.ContactsResult{}, err
	}
	// Opening the "new message" field is when fresh contacts are wanted.
	e.goSafely(func() { e.refreshContacts(false) })
	all, top, err := e.people(ctx, d)
	if err != nil {
		return api.ContactsResult{}, err
	}
	out := api.ContactsResult{Contacts: []api.Contact{}}
	q := strings.ToLower(strings.TrimSpace(p.Query))
	if q == "" {
		out.Contacts = append(out.Contacts, top...)
		return out, nil
	}
	limit := p.Limit
	if limit <= 0 {
		limit = 30
	}
	digits := notDigit.ReplaceAllString(q, "")
	for _, c := range all {
		if strings.Contains(strings.ToLower(c.Name), q) || (len(digits) >= 3 && strings.Contains(numberKey(c.Number), digits)) {
			if out.Contacts = append(out.Contacts, c); len(out.Contacts) == limit {
				break
			}
		}
	}
	return out, nil
}

// refreshContacts reads the phone's contacts, at most daily unless forced.
func (e *Engine) refreshContacts(force bool) {
	_ = e.once("contacts", func() error {
		d, err := e.opened()
		if err != nil || !e.connected() {
			return err
		}
		if raw, ok, _ := d.KV(e.ctx, "contacts_fetched_at"); ok && !force {
			var us int64
			for _, r := range raw {
				us = us*10 + int64(r-'0')
			}
			if time.Since(time.UnixMicro(us)) < contactsMaxAge {
				return nil
			}
		}
		ctx, cancel := e.req()
		defer cancel()
		all, err := e.phone.ListContacts(ctx)
		if err != nil {
			e.log.Warn().Err(err).Msg("reading contacts failed")
			return err
		}
		top, err := e.phone.ListTopContacts(ctx)
		if err != nil {
			e.log.Warn().Err(err).Msg("reading frequent contacts failed")
			return err
		}
		if err := d.SetContacts(e.ctx, all, top, time.Now()); err != nil {
			return err
		}
		e.q.MarkDirty("contacts")
		return nil
	})
}

// startChat finds or creates the chat with these numbers (two or more make
// an RCS group).
func (e *Engine) startChat(ctx context.Context, p api.StartChatParams) (api.ChatResult, error) {
	d, err := e.opened()
	if err != nil {
		return api.ChatResult{}, err
	}
	if len(p.Numbers) == 0 {
		return api.ChatResult{}, api.Errorf(api.ErrInvalid, "Add at least one person.")
	}
	rctx, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()
	asOf := e.tick()
	conv, err := e.phone.GetOrCreateConversation(rctx, p.Numbers, p.GroupName)
	if err != nil {
		return api.ChatResult{}, api.Errorf(api.ErrRefused, "%s", e.explain(err))
	}
	if conv == nil || conv.ID == "" {
		return api.ChatResult{}, api.Errorf(api.ErrRefused, "The phone didn’t open a conversation.")
	}
	if err := e.storeChats(d, asOf, []*gm.Conversation{conv}); err != nil {
		return api.ChatResult{}, err
	}
	return e.chat(ctx, api.ConvParams{ConvID: conv.ID})
}

// ---- pictures ----

var notFileChar = regexp.MustCompile(`[^A-Za-z0-9_.-]`)

// avatarPath is where a contact's or group's picture is kept (the previous
// version's naming). Keys: a participant id, or "g:<chat id>" for a group.
func (e *Engine) avatarPath(key string) string {
	return filepath.Join(e.dir, "avatars", notFileChar.ReplaceAllString(key, "_")+".img")
}

// avatarFile gives the picture for a key if it is here, and makes sure it
// gets fetched if it is unknown or was last asked for more than a day ago.
func (e *Engine) avatarFile(ctx context.Context, p api.AvatarParams) (api.PathResult, error) {
	d, err := e.opened()
	if err != nil || p.PhotoKey == "" {
		return api.PathResult{}, err
	}
	e.mu.Lock()
	if e.avatarChecked == nil {
		e.mu.Unlock()
		checked, err := d.AvatarsChecked(ctx)
		if err != nil {
			return api.PathResult{}, err
		}
		e.mu.Lock()
		if e.avatarChecked == nil {
			e.avatarChecked = checked
		}
	}
	last, known := e.avatarChecked[p.PhotoKey]
	stale := !known || time.Since(time.UnixMilli(last)) > avatarMaxAge
	start := false
	if stale && !e.avatarPending[p.PhotoKey] {
		e.avatarPending[p.PhotoKey] = true
		start = !e.avatarRunning
		if start {
			e.avatarRunning = true
		}
	}
	e.mu.Unlock()
	if start {
		e.goSafely(e.runAvatars)
	}
	if path := e.avatarPath(p.PhotoKey); exists(path) {
		return api.PathResult{Path: path}, nil
	}
	return api.PathResult{}, nil
}

// resumeAvatars continues fetching pictures that were asked for while the
// phone couldn't be reached.
func (e *Engine) resumeAvatars() {
	e.mu.Lock()
	start := len(e.avatarPending) > 0 && !e.avatarRunning
	if start {
		e.avatarRunning = true
	}
	e.mu.Unlock()
	if start {
		e.goSafely(e.runAvatars)
	}
}

func (e *Engine) runAvatars() {
	wait := avatarDebounce // gather the keys one screen asks for
	for {
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(wait):
		}
		e.mu.Lock()
		if len(e.avatarPending) == 0 || e.conn != api.ConnConnected || e.guest {
			// Kept for when the connection is back (resumeAvatars).
			e.avatarRunning = false
			e.mu.Unlock()
			return
		}
		var keys []string
		for k := range e.avatarPending {
			keys = append(keys, k)
		}
		e.avatarPending = map[string]bool{}
		e.mu.Unlock()
		slices.Sort(keys)
		if err := e.fetchAvatars(keys); err != nil {
			// Usually the phone not answering: leave the rest for later.
			e.log.Warn().Err(err).Msg("fetching pictures failed; backing off")
			e.mu.Lock()
			for _, k := range keys {
				if last, ok := e.avatarChecked[k]; !ok || time.Since(time.UnixMilli(last)) > avatarMaxAge {
					e.avatarPending[k] = true
				}
			}
			e.mu.Unlock()
			wait = avatarBackoff
			continue
		}
		wait = avatarDebounce
	}
}

func (e *Engine) fetchAvatars(keys []string) error {
	d, err := e.opened()
	if err != nil {
		return err
	}
	checked := map[string]int64{}
	var scopes []string
	store := func(key string, data []byte) {
		checked[key] = time.Now().UnixMilli()
		path := e.avatarPath(key)
		old, _ := os.ReadFile(path)
		switch {
		case len(data) == 0: // no picture: initials are shown
			if old != nil {
				_ = os.Remove(path)
				scopes = append(scopes, "avatar:"+key)
			}
		case string(old) != string(data):
			if os.MkdirAll(filepath.Dir(path), 0o700) == nil && os.WriteFile(path, data, 0o600) == nil {
				scopes = append(scopes, "avatar:"+key)
			}
		}
	}
	defer func() {
		e.mu.Lock()
		for k, ms := range checked {
			e.avatarChecked[k] = ms
		}
		e.mu.Unlock()
		_ = d.SetAvatarsChecked(e.ctx, checked)
		if len(scopes) > 0 {
			e.q.MarkDirty(scopes...)
		}
	}()
	var people, groups []string
	for _, k := range keys {
		if strings.HasPrefix(k, "g:") {
			groups = append(groups, k)
		} else {
			people = append(people, k)
		}
	}
	for len(people) > 0 {
		batch := people[:min(avatarBatch, len(people))]
		people = people[len(batch):]
		ctx, cancel := e.req()
		got, err := e.phone.Thumbnails(ctx, batch)
		cancel()
		if err != nil {
			return err
		}
		for _, id := range batch {
			store(id, got[id])
		}
	}
	for _, k := range groups {
		var data []byte
		if c, err := d.Conversation(e.ctx, strings.TrimPrefix(k, "g:")); err == nil && c != nil && c.GroupAvatarURL != "" {
			ctx, cancel := e.req()
			data, err = e.phone.GroupAvatar(ctx, c.GroupAvatarURL)
			cancel()
			if err != nil {
				return err
			}
		}
		store(k, data)
	}
	return nil
}

// ---- search ----

// search finds chats by name, person or number, and messages by text: in
// all chats, or (ConvID set) in one.
func (e *Engine) search(ctx context.Context, p api.SearchParams) (api.SearchResults, error) {
	out := api.SearchResults{Chats: []api.Chat{}, Messages: []api.SearchHit{}}
	d, err := e.opened()
	if err != nil {
		return out, err
	}
	q := strings.TrimSpace(p.Query)
	if q == "" {
		return out, nil
	}
	if p.ConvID == "" {
		lower := strings.ToLower(q)
		digits := notDigit.ReplaceAllString(q, "")
		chats, err := d.AllChats(ctx)
		if err != nil {
			return out, err
		}
		now := time.Now()
		for i := range chats {
			c := &chats[i]
			match := strings.Contains(strings.ToLower(c.Name), lower)
			for _, part := range c.Participants {
				match = match || strings.Contains(strings.ToLower(part.FullName), lower) ||
					(len(digits) >= 3 && strings.Contains(notDigit.ReplaceAllString(part.Number, ""), digits))
			}
			if match {
				if out.Chats = append(out.Chats, e.toChat(c, now)); len(out.Chats) == searchChats {
					break
				}
			}
		}
	}
	// One character matches nearly everything; wait for a second.
	if utf8.RuneCountInString(q) < 2 {
		return out, nil
	}
	limit := p.Limit
	if limit <= 0 {
		limit = searchDefault
	}
	hits, err := d.Search(ctx, q, p.ConvID, limit)
	if err != nil {
		return out, err
	}
	infos := map[string]chatInfo{}
	for i := range hits {
		h := &hits[i]
		info, ok := infos[h.ConversationID]
		if !ok {
			if info, err = e.chatInfo(ctx, d, h.ConversationID); err != nil {
				return out, err
			}
			infos[h.ConversationID] = info
		}
		out.Messages = append(out.Messages, api.SearchHit{Message: toMessage(&h.Row, info), Snippet: h.Snippet})
	}
	return out, nil
}

// sharedItems lists what was shared in a chat: photos and videos, files, or
// messages that may hold a link (the app finds the links in their text).
func (e *Engine) sharedItems(ctx context.Context, p api.SharedItemsParams) (api.SharedItems, error) {
	out := api.SharedItems{Items: []api.SharedItem{}}
	d, err := e.opened()
	if err != nil {
		return out, err
	}
	limit := p.Limit
	if limit <= 0 {
		limit = 500
	}
	info, err := e.chatInfo(ctx, d, p.ConvID)
	if err != nil {
		return out, err
	}
	switch p.Kind {
	case "media", "files":
		rows, err := d.SharedAttachments(ctx, p.ConvID, p.Kind == "media", limit, p.Offset)
		if err != nil {
			return out, err
		}
		for i := range rows {
			out.Items = append(out.Items, api.SharedItem{Message: toMessage(&rows[i].Row, info), Attachment: rows[i].Index})
		}
	case "links":
		rows, err := d.LinkCandidates(ctx, p.ConvID, limit, p.Offset)
		if err != nil {
			return out, err
		}
		for i := range rows {
			out.Items = append(out.Items, api.SharedItem{Message: toMessage(&rows[i], info), Attachment: -1})
		}
	default:
		return out, api.Errorf(api.ErrInvalid, "no such list: %s", p.Kind)
	}
	out.Complete, _ = d.HistoryDone(ctx, p.ConvID)
	return out, nil
}
