package gm

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

// Contact is a phone contact as the UI sees it.
type Contact struct {
	ParticipantID   string `json:"participantId,omitempty"`
	ContactID       string `json:"contactId,omitempty"`
	Name            string `json:"name"`
	Number          string `json:"number"`
	FormattedNumber string `json:"formattedNumber,omitempty"`
	Color           string `json:"color,omitempty"`
}

func convertContacts(in []*gmproto.Contact) []Contact {
	out := make([]Contact, 0, len(in))
	for _, c := range in {
		n := c.GetNumber()
		num := n.GetNumber()
		if num == "" {
			num = n.GetNumber2()
		}
		out = append(out, Contact{
			ParticipantID:   c.GetParticipantID(),
			ContactID:       c.GetContactID(),
			Name:            c.GetName(),
			Number:          num,
			FormattedNumber: n.GetFormattedNumber(),
			Color:           c.GetAvatarHexColor(),
		})
	}
	return out
}

// ListContacts returns the phone's contacts (libgm requests up to 350).
func (c *Core) ListContacts(ctx context.Context) ([]Contact, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	resp, err := cli.ListContacts(ctx, "") // first page only
	if err != nil {
		return nil, err
	}
	return convertContacts(resp.GetContacts()), nil
}

// ListTopContacts returns the phone's frequent contacts (about 8).
func (c *Core) ListTopContacts(ctx context.Context) ([]Contact, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	resp, err := cli.ListTopContacts(ctx)
	if err != nil {
		return nil, err
	}
	return convertContacts(resp.GetContacts()), nil
}

// CleanPhoneNumber strips formatting ("+1 (555) 123-4567" → "+15551234567"),
// keeping a leading +. Anything other than digits, spaces and ()-./ is an error,
// so a typo can't start a chat with the wrong number.
func CleanPhoneNumber(s string) (string, error) {
	s = strings.TrimSpace(s)
	var b strings.Builder
	for i, r := range s {
		switch {
		case r >= '0' && r <= '9':
			b.WriteRune(r)
		case r == '+' && i == 0:
			b.WriteRune(r)
		case strings.ContainsRune(" ()-./", r):
		default:
			return "", fmt.Errorf("not a phone number: %q", s)
		}
	}
	out := b.String()
	if len(strings.TrimPrefix(out, "+")) < 3 {
		return "", fmt.Errorf("not a phone number: %q", s)
	}
	return out, nil
}

// ErrNoRecipients is returned when starting a conversation with no numbers.
var ErrNoRecipients = errors.New("no recipients")

// GetOrCreateConversation opens (or creates) the conversation with numbers.
// Two or more numbers create an RCS group, named groupName if given. Google
// answers CREATE_RCS when the group must be confirmed as an RCS group; we
// then repeat the request with CreateRCSGroup set (as the mautrix bridge does).
func (c *Core) GetOrCreateConversation(ctx context.Context, numbers []string, groupName string) (*Conversation, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	req := &gmproto.GetOrCreateConversationRequest{}
	for _, raw := range numbers {
		n, err := CleanPhoneNumber(raw)
		if err != nil {
			return nil, err
		}
		req.Numbers = append(req.Numbers, &gmproto.ContactNumber{MysteriousInt: 2, Number: n, Number2: n})
	}
	if len(req.Numbers) == 0 {
		return nil, ErrNoRecipients
	}
	if len(req.Numbers) > 1 && groupName != "" {
		req.RCSGroupName = &groupName
	}
	resp, err := cli.GetOrCreateConversation(ctx, req)
	if err != nil {
		return nil, err
	}
	if resp.GetStatus() == gmproto.GetOrCreateConversationResponse_CREATE_RCS && len(req.Numbers) > 1 {
		if req.RCSGroupName == nil {
			empty := ""
			req.RCSGroupName = &empty
		}
		yes := true
		req.CreateRCSGroup = &yes
		if resp, err = cli.GetOrCreateConversation(ctx, req); err != nil {
			return nil, err
		}
	}
	if resp.GetConversation().GetConversationID() == "" {
		return nil, errors.New("phone did not return a conversation")
	}
	return c.cacheConversation(resp.GetConversation()), nil
}

// Thumbnails fetches contact photos for participant IDs. A participant with
// no photo maps to an empty slice (meaning "remove the avatar").
func (c *Core) Thumbnails(ctx context.Context, participantIDs []string) (map[string][]byte, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	out := make(map[string][]byte, len(participantIDs))
	for _, id := range participantIDs {
		out[id] = nil
	}
	for start := 0; start < len(participantIDs); start += 50 {
		end := min(start+50, len(participantIDs))
		resp, err := cli.GetParticipantThumbnail(ctx, participantIDs[start:end]...)
		if err != nil {
			return nil, err
		}
		for _, t := range resp.GetThumbnail() {
			out[t.GetIdentifier()] = t.GetData().GetImageBuffer()
		}
	}
	return out, nil
}

// GroupAvatar downloads a group conversation's picture.
func (c *Core) GroupAvatar(ctx context.Context, url string) ([]byte, error) {
	cli, err := c.client()
	if err != nil {
		return nil, err
	}
	return cli.DownloadAvatar(ctx, url)
}

// otherNumber is the visible non-me participant's number in a 1:1 chat.
func (c *Core) otherNumber(ctx context.Context, convID string) string {
	conv, err := c.conversation(ctx, convID)
	if err != nil || conv.IsGroup {
		return ""
	}
	for _, p := range conv.Participants {
		if p.IsVisible && !p.IsMe && p.Number != "" {
			return p.Number
		}
	}
	return ""
}

// SetBlocked blocks (optionally reporting spam) or unblocks a conversation.
// Unlike archive/mute this uses the DeleteData variant, as the bridge does.
func (c *Core) SetBlocked(ctx context.Context, convID string, blocked, report bool) error {
	cli, err := c.client()
	if err != nil {
		return err
	}
	action := gmproto.ConversationActionStatus_UNBLOCK
	var action5 *gmproto.ConversationAction5
	if blocked {
		action5 = &gmproto.ConversationAction5{Field2: true}
		action = gmproto.ConversationActionStatus_BLOCK
		if report {
			action = gmproto.ConversationActionStatus_BLOCK_AND_REPORT
		}
	} else if report {
		return errors.New("can't report spam without blocking")
	}
	data := &gmproto.DeleteConversationData{ConversationID: convID}
	if phone := c.otherNumber(ctx, convID); phone != "" {
		data.Phone = &phone
	}
	resp, err := cli.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
		Action:         action,
		ConversationID: convID,
		Action5:        action5,
		Data:           &gmproto.UpdateConversationRequest_DeleteData{DeleteData: data},
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("block change rejected by phone")
	}
	return nil
}

// RenameGroup renames an RCS group conversation.
func (c *Core) RenameGroup(ctx context.Context, convID, name string) error {
	name = strings.TrimSpace(name)
	if name == "" {
		return errors.New("group name can't be empty")
	}
	conv, err := c.conversation(ctx, convID)
	if err != nil {
		return err
	}
	if !conv.IsGroup || !conv.IsRCS {
		return errors.New("only RCS groups can be renamed")
	}
	cli, err := c.client()
	if err != nil {
		return err
	}
	resp, err := cli.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
		Action:         gmproto.ConversationActionStatus_RENAME_GROUP,
		ConversationID: convID,
		Data:           &gmproto.UpdateConversationRequest_RenameData{RenameData: &gmproto.RenameGroupData{Name: name}},
	})
	if err != nil {
		return err
	}
	if !resp.GetSuccess() {
		return errors.New("rename rejected by phone")
	}
	return nil
}
