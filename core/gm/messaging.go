package gm

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/util"
)

type Folder int

const (
	FolderInbox   Folder = Folder(gmproto.ListConversationsRequest_INBOX)
	FolderArchive Folder = Folder(gmproto.ListConversationsRequest_ARCHIVE)
	FolderSpam    Folder = Folder(gmproto.ListConversationsRequest_SPAM_BLOCKED)
)

// Cursor is an opaque pagination token for message history (nil = newest page).
type Cursor struct {
	LastItemID        string `json:"lastItemId"`
	LastItemTimestamp int64  `json:"lastItemTimestamp"`
}

func (cur *Cursor) proto() *gmproto.Cursor {
	if cur == nil {
		return nil
	}
	return &gmproto.Cursor{LastItemID: cur.LastItemID, LastItemTimestamp: cur.LastItemTimestamp}
}

func fromProtoCursor(c *gmproto.Cursor) *Cursor {
	if c == nil || c.GetLastItemID() == "" {
		return nil
	}
	return &Cursor{LastItemID: c.GetLastItemID(), LastItemTimestamp: c.GetLastItemTimestamp()}
}

// ListConversations returns up to count conversations from a folder, newest first.
func (c *Core) ListConversations(ctx context.Context, folder Folder, count int) ([]*Conversation, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	resp, err := cli.ListConversations(ctx, &gmproto.ListConversationsRequest{
		Count:  int64(count),
		Folder: gmproto.ListConversationsRequest_Folder(folder),
	})
	if err != nil {
		return nil, err
	}
	out := make([]*Conversation, 0, len(resp.GetConversations()))
	for _, conv := range resp.GetConversations() {
		out = append(out, c.cacheConversation(conv))
	}
	return out, nil
}

// ConversationPage is one page of a folder listing.
type ConversationPage struct {
	Conversations []*Conversation `json:"conversations"`
	Next          *Cursor         `json:"next,omitempty"` // nil at the end of the folder
}

// ListConversationsPage lists one page of a folder starting after cursor
// (nil for the newest). Used for the archive, which can hold hundreds of chats.
func (c *Core) ListConversationsPage(ctx context.Context, folder Folder, count int, cursor *Cursor) (*ConversationPage, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	resp, err := cli.ListConversations(ctx, &gmproto.ListConversationsRequest{
		Count:  int64(count),
		Folder: gmproto.ListConversationsRequest_Folder(folder),
		Cursor: cursor.proto(),
	})
	if err != nil {
		return nil, err
	}
	page := &ConversationPage{Next: fromProtoCursor(resp.GetCursor())}
	for _, conv := range resp.GetConversations() {
		page.Conversations = append(page.Conversations, c.cacheConversation(conv))
	}
	if len(page.Conversations) == 0 || (page.Next != nil && cursor != nil && *page.Next == *cursor) {
		page.Next = nil
	}
	return page, nil
}

type MessagePage struct {
	Messages []*Message `json:"messages"` // newest first as returned by the phone
	Total    int64      `json:"total"`
	Next     *Cursor    `json:"next,omitempty"` // nil when the start of history is reached
}

// FetchMessages pages backwards through a conversation's history.
func (c *Core) FetchMessages(ctx context.Context, convID string, count int, cursor *Cursor) (*MessagePage, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	resp, err := cli.FetchMessages(ctx, convID, int64(count), cursor.proto())
	if err != nil {
		return nil, err
	}
	page := &MessagePage{Total: resp.GetTotalMessages(), Next: fromProtoCursor(resp.GetCursor())}
	for _, m := range resp.GetMessages() {
		page.Messages = append(page.Messages, convertMessage(m))
	}
	// Guard against a cursor that doesn't advance (would loop forever in backfill).
	if page.Next != nil && cursor != nil && *page.Next == *cursor {
		page.Next = nil
	}
	if len(page.Messages) == 0 {
		page.Next = nil
	}
	return page, nil
}

// newTmpID returns a UUID, matching the official app (and libgm). A custom
// format appeared to stop the phone echoing the tmp ID back on the sent message.
func newTmpID() string { return util.GenerateTmpID() }

// NewTmpID makes the id that ties a sent message to the phone's echo of it (a
// UUID: the phone doesn't echo anything else).
func NewTmpID() string { return newTmpID() }

type SendOptions struct {
	ReplyToID string
	// SIMNumber overrides the conversation's default SIM (0 = default).
	SIMNumber int32
	// TmpID is the caller's ID for this message (a UUID, as newTmpID makes);
	// empty generates one. The app picks it up front so its "Sending…"
	// bubble matches the phone's echo even when the echo arrives before the
	// send call returns.
	TmpID string
	// MIME is the file's type when the caller knows it (SendFile); empty
	// works it out from the name, then the content.
	MIME string
}

// fileMIME picks the type a file is uploaded as: the caller's if given, else
// by extension, else sniffed from the content. Lower case, because libgm's
// format table is (a system MIME database may say "audio/AMR").
func fileMIME(path string, data []byte, given string) string {
	given = strings.ToLower(strings.TrimSpace(given))
	if given != "" && given != "application/octet-stream" {
		return given
	}
	t := mime.TypeByExtension(filepath.Ext(path))
	if t == "" {
		t = http.DetectContentType(data)
	}
	return strings.ToLower(t)
}

// MIMEOf is the type a file would be sent as: by its name, else by its
// first bytes.
func MIMEOf(path string) string {
	var head []byte
	if f, err := os.Open(path); err == nil {
		buf := make([]byte, 512)
		n, _ := io.ReadFull(f, buf)
		head = buf[:n]
		f.Close()
	}
	return fileMIME(path, head, "")
}

func (c *Core) buildSend(ctx context.Context, convID string, opts SendOptions) (*gmproto.SendMessageRequest, error) {
	conv, err := c.conversation(ctx, convID)
	if err != nil {
		return nil, err
	}
	tmp := opts.TmpID
	if tmp == "" {
		tmp = newTmpID()
	}
	sim := conv.simPayload
	if opts.SIMNumber != 0 {
		sim = &gmproto.SIMPayload{SIMNumber: opts.SIMNumber}
	}
	req := &gmproto.SendMessageRequest{
		ConversationID: convID,
		MessagePayload: &gmproto.MessagePayload{
			TmpID:          tmp,
			TmpID2:         tmp,
			ConversationID: convID,
			ParticipantID:  conv.OutgoingID,
		},
		SIMPayload: sim,
		TmpID:      tmp,
	}
	if opts.ReplyToID != "" {
		req.Reply = &gmproto.ReplyPayload{MessageID: opts.ReplyToID}
	}
	return req, nil
}

func (c *Core) send(ctx context.Context, req *gmproto.SendMessageRequest) (string, error) {
	cli, err := c.client()
	if err != nil {
		return "", err
	}
	resp, err := cli.SendMessage(ctx, req)
	if err != nil {
		return "", err
	}
	if resp.GetStatus() != gmproto.SendMessageResponse_SUCCESS {
		return "", fmt.Errorf("send failed: %s", resp.GetStatus())
	}
	return req.TmpID, nil
}

// SendText sends a text message. Returns the tmpID; the real message (with its
// server ID) arrives later as an EvMessage with the same TmpID.
func (c *Core) SendText(ctx context.Context, convID, text string, opts SendOptions) (string, error) {
	req, err := c.buildSend(ctx, convID, opts)
	if err != nil {
		return "", err
	}
	req.MessagePayload.MessageInfo = []*gmproto.MessageInfo{{
		Data: &gmproto.MessageInfo_MessageContent{MessageContent: &gmproto.MessageContent{Content: text}},
	}}
	return c.send(ctx, req)
}

// SendFile uploads a file and sends it as media. A caption, if any, is sent as
// a separate text message (captioned media is unreliable; mautrix issue #95).
func (c *Core) SendFile(ctx context.Context, convID, path, caption string, opts SendOptions) (string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return "", err
	}
	mimeType := fileMIME(path, data, opts.MIME)
	cli, err := c.client()
	if err != nil {
		return "", err
	}
	media, err := cli.UploadMedia(ctx, data, filepath.Base(path), mimeType)
	if err != nil {
		return "", fmt.Errorf("upload: %w", err)
	}
	req, err := c.buildSend(ctx, convID, opts)
	if err != nil {
		return "", err
	}
	req.MessagePayload.MessageInfo = []*gmproto.MessageInfo{{
		Data: &gmproto.MessageInfo_MediaContent{MediaContent: media},
	}}
	tmp, err := c.send(ctx, req)
	if err != nil || caption == "" {
		return tmp, err
	}
	_, err = c.SendText(ctx, convID, caption, SendOptions{SIMNumber: opts.SIMNumber})
	return tmp, err
}

// React adds (or removes) an emoji reaction. Any emoji is allowed.
func (c *Core) React(ctx context.Context, convID, msgID, emoji string, remove bool) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	action := gmproto.SendReactionRequest_ADD
	if remove {
		action = gmproto.SendReactionRequest_REMOVE
	}
	var sim *gmproto.SIMPayload
	if conv, err := c.conversation(ctx, convID); err == nil {
		sim = conv.simPayload
	}
	resp, err := cli.SendReaction(ctx, &gmproto.SendReactionRequest{
		MessageID:    msgID,
		ReactionData: gmproto.MakeReactionData(emoji),
		Action:       action,
		SIMPayload:   sim,
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("reaction rejected by phone")
	}
	return nil
}

func (c *Core) MarkRead(ctx context.Context, convID, msgID string) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	return cli.MarkRead(ctx, convID, msgID)
}

func (c *Core) SetTyping(ctx context.Context, convID string, typing bool) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	var sim *gmproto.SIMPayload
	if conv, err := c.conversation(ctx, convID); err == nil {
		sim = conv.simPayload
	}
	return cli.SetTyping(ctx, convID, typing, sim)
}

// DeleteMessage deletes a message on this account's devices only.
func (c *Core) DeleteMessage(ctx context.Context, msgID string) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	resp, err := cli.DeleteMessage(ctx, msgID)
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("delete rejected by phone")
	}
	return nil
}

func (c *Core) updateConversation(ctx context.Context, convID string, data *gmproto.UpdateConversationData, action gmproto.ConversationActionStatus) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	data.ConversationID = convID
	resp, err := cli.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
		Data:           &gmproto.UpdateConversationRequest_UpdateData{UpdateData: data},
		Action:         action,
		ConversationID: convID,
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("update rejected by phone")
	}
	return nil
}

// archiveRequest is what the web client sends: the action and the
// conversation, nothing else. (Setting the conversation's status field
// instead, as this did before, is answered "success" and changes nothing.)
func archiveRequest(convID string, archived bool) *gmproto.UpdateConversationRequest {
	action := ActionUnarchive
	if archived {
		action = ActionArchive
	}
	return &gmproto.UpdateConversationRequest{ConversationID: convID, Action: action}
}

// SetArchived moves a conversation into or out of the archive. The phone
// answers "success" whether or not it did anything, so the conversation is
// read back and an error returned if it didn't move.
func (c *Core) SetArchived(ctx context.Context, convID string, archived bool) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	what := "unarchive"
	if archived {
		what = "archive"
	}
	return c.actionVerified(ctx, cli, archiveRequest(convID, archived), what,
		func(raw *gmproto.Conversation) bool { return isArchived(raw.GetStatus()) == archived })
}

// readBackWaits is when the conversation is read back after an action. The
// change usually shows within a second; once it took longer than three.
var readBackWaits = []time.Duration{300 * time.Millisecond, time.Second, 2 * time.Second, 3 * time.Second}

// actionVerified sends a conversation action and reads the conversation back
// until done reports that it took effect. The phone answers "success" to
// anything, so the answer alone proves nothing.
func (c *Core) actionVerified(ctx context.Context, cli *libgm.Client, req *gmproto.UpdateConversationRequest, what string, done func(*gmproto.Conversation) bool) error {
	resp, err := cli.UpdateConversation(ctx, req)
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("update rejected by phone")
	}
	for _, wait := range readBackWaits {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
		raw, err := cli.GetConversation(ctx, req.GetConversationID())
		if err != nil {
			return nil // done as far as we know; the check itself failed
		}
		if done(raw) {
			c.cacheConversation(raw)
			return nil
		}
	}
	return fmt.Errorf("the phone didn't %s the conversation", what)
}

func isArchived(st gmproto.ConversationStatus) bool {
	return st == gmproto.ConversationStatus_ARCHIVED || st == gmproto.ConversationStatus_KEEP_ARCHIVED
}

// SetMuted turns Hide Alerts on or off on the phone (conversation actions 5
// and 6, as the web client does) and checks that it took.
func (c *Core) SetMuted(ctx context.Context, convID string, muted bool) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	what := "unmute"
	if muted {
		what = "mute"
	}
	return c.actionVerified(ctx, cli, muteRequest(convID, muted), what,
		func(raw *gmproto.Conversation) bool { return conversationMuted(raw) == muted })
}

// MarkUnread marks a conversation unread on the phone (action 14). Reading
// it again is an ordinary MarkRead of its newest message.
func (c *Core) MarkUnread(ctx context.Context, convID string) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	return c.actionVerified(ctx, cli, markUnreadRequest(convID), "mark unread",
		func(raw *gmproto.Conversation) bool { return raw.GetUnread() })
}

// DeleteConversation deletes a whole conversation on the phone. For 1:1 chats
// the phone expects the other participant's number (as the bridge does).
func (c *Core) DeleteConversation(ctx context.Context, convID string) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	if err := cli.DeleteConversation(ctx, convID, c.otherNumber(ctx, convID)); err != nil {
		return err
	}
	c.mu.Lock()
	delete(c.convs, convID)
	c.mu.Unlock()
	return nil
}

// DownloadMedia fetches and decrypts a media attachment.
func (c *Core) DownloadMedia(ctx context.Context, m Media, w io.Writer) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	rc, err := cli.DownloadMedia(ctx, m.ID, m.Key)
	if err != nil {
		return err
	}
	defer rc.Close()
	_, err = io.Copy(w, rc)
	return err
}

// RequestFullMedia asks the phone to upload an attachment it only sent a
// thumbnail (or nothing) for. The phone answers with a message update that
// carries the media ID; there's no direct reply.
func (c *Core) RequestFullMedia(ctx context.Context, messageID, actionMessageID string) error {
	if messageID == "" || actionMessageID == "" {
		return fmt.Errorf("message and action message IDs required")
	}
	cli, err := c.client()
	if err != nil {
		return err
	}
	_, err = cli.GetFullSizeImage(ctx, messageID, actionMessageID)
	return err
}
