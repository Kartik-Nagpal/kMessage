// Package gmfake is a phone that isn't there: an in-memory stand-in for
// Google Messages that the engine's tests run against.
//
// A test fills it with chats and messages, sets how it should misbehave
// (answer late, lose an echo, say "success" and do nothing, drop the
// connection), runs the engine, and reads back what the engine asked of it.
// Everything it does on its own (echoing a sent message, pushing an update)
// goes through the time package, so tests can run under testing/synctest
// with no real waiting.
package gmfake

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sort"
	"strings"
	"sync"
	"time"

	"kmessage/core/gm"
)

// Call is one request the engine made.
type Call struct {
	Method string
	Args   []any
}

func (c Call) String() string { return fmt.Sprintf("%s%v", c.Method, c.Args) }

// Phone implements gm.Client.
type Phone struct {
	mu      sync.Mutex
	handler func(gm.Event)
	state   gm.ConnState
	convs   map[string]*gm.Conversation
	msgs    map[string][]*gm.Message // per chat, newest first
	calls   []Call
	fail    map[string][]error
	nextID  int

	// Session: whether a saved sign-in exists.
	Session bool
	// Storage is what SessionStorage reports.
	Storage string
	// EchoDelay is how long after accepting a send the phone pushes the
	// message back ("sent"). Negative: it never does (a lost push).
	EchoDelay time.Duration
	// AcceptDelay is how long a send takes to be answered.
	AcceptDelay time.Duration
	// EchoFirst pushes the echo before the send call returns.
	EchoFirst bool
	// SendHangs makes a send never answer: the call returns only when its
	// context ends (the app is killed, or gives up). SendLost says whether
	// the phone got such a message anyway (false) or not (true).
	SendHangs, SendLost bool
	// NoTmpID makes the phone drop the sender's id from its echo.
	NoTmpID bool
	// SendVanishes makes the phone accept a send and then never have it.
	SendVanishes bool
	// IgnoreActions makes archive, mute and mark-unread answer "success" and
	// change nothing, as the real phone does for requests it doesn't understand.
	IgnoreActions bool
	// Silent stops the phone pushing anything by itself (this device isn't
	// the active one): requests are still answered.
	Silent bool
	// ListDelay is how long a chat list takes to come back. The list is as
	// the phone had it when asked, so a change made meanwhile isn't in it.
	ListDelay time.Duration
	// FetchDelay is how long a page of messages takes to come back.
	FetchDelay time.Duration
	// EmptyPages makes the next so many requests for an older page of
	// messages come back empty, as if the chat ended there (the real phone
	// does this now and then).
	EmptyPages int
	// Contacts and TopContacts are what the contact lists return.
	Contacts, TopContacts []gm.Contact
	// Thumbs maps participant id to picture bytes.
	Thumbs map[string][]byte
	// Files maps media id to content, for DownloadMedia.
	Files map[string][]byte
}

var _ gm.Client = (*Phone)(nil)

// New makes a phone with a saved sign-in and nothing on it.
func New() *Phone {
	return &Phone{
		state: gm.StateDisconnected, Session: true, Storage: "keyring",
		convs: map[string]*gm.Conversation{}, msgs: map[string][]*gm.Message{}, fail: map[string][]error{},
		Thumbs: map[string][]byte{}, Files: map[string][]byte{},
	}
}

// ---- scripting ----

// AddChat puts a chat on the phone without announcing it.
func (p *Phone) AddChat(c gm.Conversation) *Phone {
	p.mu.Lock()
	defer p.mu.Unlock()
	cp := c
	p.convs[c.ID] = &cp
	return p
}

// AddMessages puts messages on the phone without announcing them (history).
// A message with no id gets one.
func (p *Phone) AddMessages(msgs ...gm.Message) *Phone {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, m := range msgs {
		p.store(m)
	}
	return p
}

// store adds or replaces a message and keeps the chat's summary in step.
// Caller holds mu.
func (p *Phone) store(m gm.Message) *gm.Message {
	if m.ID == "" {
		p.nextID++
		m.ID = fmt.Sprintf("m%d", p.nextID)
	}
	if m.Status == "" {
		m.Status = gm.StatusReceived
	}
	if m.Transport == "" {
		m.Transport = "rcs"
	}
	list := p.msgs[m.ConversationID]
	replaced := false
	for i, old := range list {
		if old.ID == m.ID {
			list[i], replaced = &m, true
		}
	}
	if !replaced {
		list = append(list, &m)
	}
	sort.SliceStable(list, func(i, j int) bool { return list[i].Timestamp.After(list[j].Timestamp) })
	p.msgs[m.ConversationID] = list
	if c := p.convs[m.ConversationID]; c != nil && !m.Timestamp.Before(c.LastMessageAt) && m.Status != gm.StatusTombstone {
		c.LastMessageAt, c.LastMessageID, c.Preview, c.PreviewFromMe = m.Timestamp, m.ID, m.Text, m.FromMe
		if !m.FromMe && !replaced {
			c.Unread = true
		}
	}
	return &m
}

// Receive makes a message arrive: it is stored and pushed, with the chat's
// update, as the real phone does.
func (p *Phone) Receive(m gm.Message) *gm.Message {
	p.mu.Lock()
	stored := p.store(m)
	conv := p.copyConv(m.ConversationID)
	p.mu.Unlock()
	cp := *stored
	p.Push(gm.Event{Kind: gm.EvMessage, Message: &cp})
	if conv != nil {
		p.Push(gm.Event{Kind: gm.EvConversation, Conversation: conv})
	}
	return stored
}

// Update changes a chat on the phone (as if done in Google Messages) and
// pushes the change.
func (p *Phone) Update(convID string, change func(*gm.Conversation)) {
	p.mu.Lock()
	c := p.convs[convID]
	if c == nil {
		p.mu.Unlock()
		panic("gmfake: no chat " + convID)
	}
	change(c)
	conv := p.copyConv(convID)
	p.mu.Unlock()
	p.Push(gm.Event{Kind: gm.EvConversation, Conversation: conv})
}

// Push delivers an event to the engine, unless the phone is Silent.
// Connection state changes always get through.
func (p *Phone) Push(e gm.Event) {
	p.mu.Lock()
	h, silent := p.handler, p.Silent
	if e.Kind == gm.EvState {
		p.state = e.State
	}
	p.mu.Unlock()
	if h == nil || (silent && e.Kind != gm.EvState) {
		return
	}
	if e.At.IsZero() {
		e.At = time.Now()
	}
	h(e)
}

// SetState changes the connection state and tells the engine.
func (p *Phone) SetState(s gm.ConnState, detail string) {
	p.Push(gm.Event{Kind: gm.EvState, State: s, Detail: detail})
}

// FailNext makes the next calls to method fail with the given errors, one each.
func (p *Phone) FailNext(method string, errs ...error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.fail[method] = append(p.fail[method], errs...)
}

// Calls returns the requests made so far, optionally only those to one method.
func (p *Phone) Calls(method ...string) []Call {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []Call
	for _, c := range p.calls {
		if len(method) == 0 || c.Method == method[0] {
			out = append(out, c)
		}
	}
	return out
}

// ResetCalls forgets the requests made so far.
func (p *Phone) ResetCalls() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.calls = nil
}

// Remove takes a chat off the phone without announcing it (deleted in
// Google Messages while this device wasn't listening).
func (p *Phone) Remove(convID string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	delete(p.convs, convID)
	delete(p.msgs, convID)
}

// Chat returns a copy of a chat as the phone has it (nil if it has none).
func (p *Phone) Chat(id string) *gm.Conversation {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.copyConv(id)
}

// Messages returns copies of a chat's messages, newest first.
func (p *Phone) Messages(convID string) []gm.Message {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []gm.Message
	for _, m := range p.msgs[convID] {
		out = append(out, *m)
	}
	return out
}

func (p *Phone) copyConv(id string) *gm.Conversation {
	c := p.convs[id]
	if c == nil {
		return nil
	}
	cp := *c
	cp.Participants = append([]gm.Participant(nil), c.Participants...)
	return &cp
}

// begin records a call and returns the error it should fail with, if any.
// It also refuses requests while there is no connection.
func (p *Phone) begin(method string, args ...any) error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.calls = append(p.calls, Call{method, args})
	if q := p.fail[method]; len(q) > 0 {
		p.fail[method] = q[1:]
		return q[0]
	}
	switch p.state {
	case gm.StateDisconnected, gm.StateReauthRequired:
		if method != "Connect" && method != "Pair" && method != "Reconnect" {
			return errors.New("not connected")
		}
	}
	return nil
}

// ---- gm.Client ----

func (p *Phone) OnEvent(fn func(gm.Event)) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.handler = fn
}

func (p *Phone) State() gm.ConnState {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.state
}

func (p *Phone) HasSession() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.Session
}

func (p *Phone) SessionStorage() string { return p.Storage }

func (p *Phone) SetSessionKey(key []byte) { _ = p.begin("SetSessionKey", len(key)) }

func (p *Phone) Connect(context.Context) error {
	if err := p.begin("Connect"); err != nil {
		return err
	}
	if !p.HasSession() {
		return errors.New("no session")
	}
	p.SetState(gm.StateConnecting, "")
	p.SetState(gm.StateConnected, "browser active")
	return nil
}

func (p *Phone) Disconnect() {
	_ = p.begin("Disconnect")
	p.SetState(gm.StateDisconnected, "")
}

func (p *Phone) Reconnect(ctx context.Context) error {
	if err := p.begin("Reconnect"); err != nil {
		return err
	}
	p.SetState(gm.StateDisconnected, "")
	p.SetState(gm.StateConnected, "browser active")
	return nil
}

func (p *Phone) Reactivate(context.Context) error {
	if err := p.begin("Reactivate"); err != nil {
		return err
	}
	p.mu.Lock()
	p.Silent = false
	p.mu.Unlock()
	p.SetState(gm.StateConnected, "browser active")
	return nil
}

func (p *Phone) PairWithContexts(_, _ context.Context, cookies map[string]string, emoji func(string)) error {
	if err := p.begin("Pair", len(cookies)); err != nil {
		return err
	}
	emoji("🦊")
	p.mu.Lock()
	p.Session = true
	p.mu.Unlock()
	p.SetState(gm.StateConnected, "browser active")
	return nil
}

func (p *Phone) Unpair(context.Context) error {
	_ = p.begin("Unpair")
	p.mu.Lock()
	p.Session = false
	p.mu.Unlock()
	p.SetState(gm.StateDisconnected, "unpaired")
	return nil
}

func inFolder(c *gm.Conversation, f gm.Folder) bool {
	switch {
	case c.Deleted:
		return false
	case f == gm.FolderSpam:
		return c.Blocked
	case f == gm.FolderArchive:
		return c.Archived && !c.Blocked
	}
	return !c.Archived && !c.Blocked
}

func (p *Phone) ListConversationsPage(_ context.Context, folder gm.Folder, count int, cursor *gm.Cursor) (*gm.ConversationPage, error) {
	if err := p.begin("ListConversations", folder, count, cursorKey(cursor)); err != nil {
		return nil, err
	}
	p.mu.Lock()
	delay := p.ListDelay
	defer func() { time.Sleep(delay) }()
	defer p.mu.Unlock()
	var all []*gm.Conversation
	for id, c := range p.convs {
		if inFolder(c, folder) {
			all = append(all, p.copyConv(id))
		}
	}
	sort.Slice(all, func(i, j int) bool {
		if !all[i].LastMessageAt.Equal(all[j].LastMessageAt) {
			return all[i].LastMessageAt.After(all[j].LastMessageAt)
		}
		return all[i].ID < all[j].ID
	})
	start := 0
	if cursor != nil {
		for i, c := range all {
			if c.ID == cursor.LastItemID {
				start = i + 1
			}
		}
	}
	end := min(start+count, len(all))
	page := &gm.ConversationPage{Conversations: all[start:end]}
	if end < len(all) && end > start {
		last := all[end-1]
		page.Next = &gm.Cursor{LastItemID: last.ID, LastItemTimestamp: last.LastMessageAt.UnixMicro()}
	}
	return page, nil
}

func cursorKey(c *gm.Cursor) string {
	if c == nil {
		return ""
	}
	return c.LastItemID
}

func (p *Phone) FetchConversation(_ context.Context, convID string) (*gm.Conversation, error) {
	if err := p.begin("FetchConversation", convID); err != nil {
		return nil, err
	}
	return p.Chat(convID), nil
}

func (p *Phone) FetchMessages(_ context.Context, convID string, count int, cursor *gm.Cursor) (*gm.MessagePage, error) {
	if err := p.begin("FetchMessages", convID, count, cursorKey(cursor)); err != nil {
		return nil, err
	}
	p.mu.Lock()
	delay := p.FetchDelay
	defer func() { time.Sleep(delay) }()
	defer p.mu.Unlock()
	all := p.msgs[convID]
	if cursor != nil && p.EmptyPages > 0 {
		p.EmptyPages--
		return &gm.MessagePage{}, nil
	}
	start := 0
	if cursor != nil {
		start = len(all)
		for i, m := range all {
			if m.Timestamp.UnixMicro() < cursor.LastItemTimestamp || m.ID == cursor.LastItemID {
				start = i
				if m.ID == cursor.LastItemID {
					start = i + 1
				}
				break
			}
		}
	}
	end := min(start+count, len(all))
	page := &gm.MessagePage{}
	for _, m := range all[start:end] {
		cp := *m
		page.Messages = append(page.Messages, &cp)
	}
	if end < len(all) && end > start {
		last := all[end-1]
		page.Next = &gm.Cursor{LastItemID: last.ID, LastItemTimestamp: last.Timestamp.UnixMicro()}
	}
	return page, nil
}

// send is the shared part of SendText and SendFile.
func (p *Phone) send(ctx context.Context, method, convID, text string, media []gm.Media, opts gm.SendOptions) (string, error) {
	if err := p.begin(method, convID, text, opts.TmpID, opts.ReplyToID); err != nil {
		return "", err
	}
	if opts.TmpID == "" {
		return "", errors.New("gmfake: the engine must choose the tmpId")
	}
	p.mu.Lock()
	echoDelay, acceptDelay, echoFirst := p.EchoDelay, p.AcceptDelay, p.EchoFirst
	hangs, lost, vanishes := p.SendHangs, p.SendLost, p.SendVanishes
	tmpID := opts.TmpID
	if p.NoTmpID {
		tmpID = ""
	}
	p.mu.Unlock()
	msg := gm.Message{ConversationID: convID, FromMe: true, Timestamp: time.Now(), Text: text, Media: media,
		ReplyToID: opts.ReplyToID, Status: gm.StatusSent, TmpID: tmpID}
	echo := func() { p.Receive(msg) }
	switch {
	case hangs:
		if !lost {
			p.mu.Lock()
			p.store(msg)
			p.mu.Unlock()
		}
		<-ctx.Done()
		return "", ctx.Err()
	case vanishes:
	case echoDelay < 0: // the push is lost; the message is still on the phone
		p.mu.Lock()
		p.store(msg)
		p.mu.Unlock()
	case echoFirst:
		echo()
	default:
		go func() {
			time.Sleep(acceptDelay + echoDelay)
			echo()
		}()
	}
	time.Sleep(acceptDelay)
	return opts.TmpID, nil
}

func (p *Phone) SendText(ctx context.Context, convID, text string, opts gm.SendOptions) (string, error) {
	return p.send(ctx, "SendText", convID, text, nil, opts)
}

func (p *Phone) SendFile(ctx context.Context, convID, path, caption string, opts gm.SendOptions) (string, error) {
	name := path[strings.LastIndexAny(path, `/\`)+1:]
	p.mu.Lock()
	p.nextID++
	media := gm.Media{ID: fmt.Sprintf("media%d", p.nextID), Name: name, MimeType: opts.MIME, Key: []byte("k")}
	p.mu.Unlock()
	return p.send(ctx, "SendFile", convID, caption, []gm.Media{media}, opts)
}

func (p *Phone) React(_ context.Context, convID, msgID, emoji string, remove bool) error {
	return p.begin("React", convID, msgID, emoji, remove)
}

func (p *Phone) MarkRead(_ context.Context, convID, msgID string) error {
	if err := p.begin("MarkRead", convID, msgID); err != nil {
		return err
	}
	p.Update(convID, func(c *gm.Conversation) { c.Unread = false })
	return nil
}

// action applies a chat action unless the phone is ignoring them, in which
// case it reports what the real client reports after its read-back fails.
func (p *Phone) action(method, convID, what string, arg any, change func(*gm.Conversation)) error {
	if err := p.begin(method, convID, arg); err != nil {
		return err
	}
	p.mu.Lock()
	ignore := p.IgnoreActions
	p.mu.Unlock()
	if ignore {
		return fmt.Errorf("the phone didn't %s the conversation", what)
	}
	p.Update(convID, change)
	return nil
}

func (p *Phone) MarkUnread(_ context.Context, convID string) error {
	return p.action("MarkUnread", convID, "mark unread", nil, func(c *gm.Conversation) { c.Unread = true })
}

func (p *Phone) SetArchived(_ context.Context, convID string, archived bool) error {
	return p.action("SetArchived", convID, map[bool]string{true: "archive", false: "unarchive"}[archived], archived,
		func(c *gm.Conversation) { c.Archived = archived })
}

func (p *Phone) SetMuted(_ context.Context, convID string, muted bool) error {
	return p.action("SetMuted", convID, map[bool]string{true: "mute", false: "unmute"}[muted], muted,
		func(c *gm.Conversation) { c.Muted = muted })
}

func (p *Phone) SetBlocked(_ context.Context, convID string, blocked, report bool) error {
	if err := p.begin("SetBlocked", convID, blocked, report); err != nil {
		return err
	}
	p.Update(convID, func(c *gm.Conversation) { c.Blocked = blocked })
	return nil
}

func (p *Phone) SetTyping(_ context.Context, convID string, typing bool) error {
	return p.begin("SetTyping", convID, typing)
}

func (p *Phone) DeleteMessage(_ context.Context, msgID string) error {
	if err := p.begin("DeleteMessage", msgID); err != nil {
		return err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	for conv, list := range p.msgs {
		for i, m := range list {
			if m.ID == msgID {
				p.msgs[conv] = append(list[:i:i], list[i+1:]...)
				return nil
			}
		}
	}
	return nil
}

func (p *Phone) DeleteConversation(_ context.Context, convID string) error {
	if err := p.begin("DeleteConversation", convID); err != nil {
		return err
	}
	p.Update(convID, func(c *gm.Conversation) { c.Deleted = true })
	return nil
}

func (p *Phone) RenameGroup(_ context.Context, convID, name string) error {
	if err := p.begin("RenameGroup", convID, name); err != nil {
		return err
	}
	p.Update(convID, func(c *gm.Conversation) { c.Name = name })
	return nil
}

func (p *Phone) GetOrCreateConversation(_ context.Context, numbers []string, groupName string) (*gm.Conversation, error) {
	if err := p.begin("GetOrCreateConversation", strings.Join(numbers, ","), groupName); err != nil {
		return nil, err
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(numbers) == 1 {
		for id, c := range p.convs {
			if !c.IsGroup && len(c.Participants) > 0 && c.Participants[0].Number == numbers[0] {
				return p.copyConv(id), nil
			}
		}
	}
	p.nextID++
	c := &gm.Conversation{ID: fmt.Sprintf("c%d", p.nextID), Name: groupName, IsGroup: len(numbers) > 1, IsRCS: true, LastMessageAt: time.Now()}
	for _, n := range numbers {
		c.Participants = append(c.Participants, gm.Participant{ID: "p" + n, Number: n, Name: n, FullName: n, IsVisible: true})
	}
	if c.Name == "" {
		c.Name = strings.Join(numbers, ", ")
	}
	p.convs[c.ID] = c
	return p.copyConv(c.ID), nil
}

func (p *Phone) ListContacts(context.Context) ([]gm.Contact, error) {
	if err := p.begin("ListContacts"); err != nil {
		return nil, err
	}
	return p.Contacts, nil
}

func (p *Phone) ListTopContacts(context.Context) ([]gm.Contact, error) {
	if err := p.begin("ListTopContacts"); err != nil {
		return nil, err
	}
	return p.TopContacts, nil
}

func (p *Phone) Thumbnails(_ context.Context, ids []string) (map[string][]byte, error) {
	if err := p.begin("Thumbnails", strings.Join(ids, ",")); err != nil {
		return nil, err
	}
	out := map[string][]byte{}
	for _, id := range ids {
		out[id] = p.Thumbs[id]
	}
	return out, nil
}

func (p *Phone) GroupAvatar(_ context.Context, url string) ([]byte, error) {
	if err := p.begin("GroupAvatar", url); err != nil {
		return nil, err
	}
	return p.Thumbs[url], nil
}

func (p *Phone) DownloadMedia(_ context.Context, m gm.Media, w io.Writer) error {
	if err := p.begin("DownloadMedia", m.ID); err != nil {
		return err
	}
	b, ok := p.Files[m.ID]
	if !ok {
		return errors.New("media not found")
	}
	_, err := w.Write(b)
	return err
}

func (p *Phone) RequestFullMedia(_ context.Context, messageID, actionMessageID string) error {
	return p.begin("RequestFullMedia", messageID, actionMessageID)
}
