package gm

import (
	"context"
	"io"
)

// Client is the phone as the engine sees it: everything kMessage asks of
// Google Messages, in kMessage's own terms. *Core is the real one (libgm);
// gmfake.Phone is a scripted one for tests. The engine depends only on this,
// which is what lets its behaviour be tested without a phone.
type Client interface {
	// OnEvent sets where pushed events go. The function is called on the
	// connection's own goroutine and must not block or make requests.
	OnEvent(func(Event))

	State() ConnState
	HasSession() bool
	// SessionStorage is how the sign-in is kept: "keyring", "file" or "".
	SessionStorage() string
	// SetSessionKey hands over the key for the saved sign-in on platforms
	// where the app holds it (Android).
	SetSessionKey(key []byte)

	Connect(ctx context.Context) error
	Disconnect()
	// Reconnect replaces a connection that may be dead. Requests already
	// waiting for the phone's answer keep waiting and get it on the new one.
	Reconnect(ctx context.Context) error
	// Reactivate makes this device the one the phone pushes updates to.
	Reactivate(ctx context.Context) error
	// PairWithContexts signs in: ctx bounds the handshake, connCtx the
	// connection that follows. emoji is called with the emoji to confirm.
	PairWithContexts(ctx, connCtx context.Context, cookies map[string]string, emoji func(string)) error
	Unpair(ctx context.Context) error

	ListConversationsPage(ctx context.Context, folder Folder, count int, cursor *Cursor) (*ConversationPage, error)
	// FetchConversation asks for one chat as it is now. It returns nil (and
	// no error) when the phone answers that it has no such chat.
	FetchConversation(ctx context.Context, convID string) (*Conversation, error)
	FetchMessages(ctx context.Context, convID string, count int, cursor *Cursor) (*MessagePage, error)

	SendText(ctx context.Context, convID, text string, opts SendOptions) (string, error)
	SendFile(ctx context.Context, convID, path, caption string, opts SendOptions) (string, error)
	React(ctx context.Context, convID, msgID, emoji string, remove bool) error
	MarkRead(ctx context.Context, convID, msgID string) error
	MarkUnread(ctx context.Context, convID string) error
	SetTyping(ctx context.Context, convID string, typing bool) error
	DeleteMessage(ctx context.Context, msgID string) error

	SetArchived(ctx context.Context, convID string, archived bool) error
	SetMuted(ctx context.Context, convID string, muted bool) error
	SetBlocked(ctx context.Context, convID string, blocked, report bool) error
	DeleteConversation(ctx context.Context, convID string) error
	RenameGroup(ctx context.Context, convID, name string) error
	GetOrCreateConversation(ctx context.Context, numbers []string, groupName string) (*Conversation, error)

	ListContacts(ctx context.Context) ([]Contact, error)
	ListTopContacts(ctx context.Context) ([]Contact, error)
	Thumbnails(ctx context.Context, participantIDs []string) (map[string][]byte, error)
	GroupAvatar(ctx context.Context, url string) ([]byte, error)

	DownloadMedia(ctx context.Context, m Media, w io.Writer) error
	RequestFullMedia(ctx context.Context, messageID, actionMessageID string) error
}

var _ Client = (*Core)(nil)

// SessionStorage implements Client.
func (c *Core) SessionStorage() string { return c.Store.Storage() }

// SetSessionKey implements Client.
func (c *Core) SetSessionKey(key []byte) { c.Store.Keys = StaticKey(key) }

// FetchConversation asks the phone for one conversation as it is now (nil
// if it has none by that id).
func (c *Core) FetchConversation(ctx context.Context, convID string) (*Conversation, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	raw, err := cli.GetConversation(ctx, convID)
	if err != nil {
		return nil, err
	}
	if raw == nil || conversationID(raw) == "" {
		return nil, nil
	}
	return c.cacheConversation(raw), nil
}
