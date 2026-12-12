package gm

import (
	"strings"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

// These types are the stable, UI-facing schema. The Flutter app only ever sees
// these (as JSON over FFI), never raw libgm protos, so upstream proto churn is
// absorbed here.

type Participant struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Number    string `json:"number,omitempty"`
	IsMe      bool   `json:"isMe,omitempty"`
	Color     string `json:"color,omitempty"`
	FullName  string `json:"fullName,omitempty"`
	IsVisible bool   `json:"isVisible,omitempty"`
}

type Conversation struct {
	ID             string        `json:"id"`
	Name           string        `json:"name"`
	IsGroup        bool          `json:"isGroup"`
	IsRCS          bool          `json:"isRcs"`
	Unread         bool          `json:"unread"`
	Pinned         bool          `json:"pinned"` // Google-side pin (read-only); seeds local pins
	Archived       bool          `json:"archived"`
	Muted          bool          `json:"muted,omitempty"`   // Hide Alerts, as the phone reports it
	Blocked        bool          `json:"blocked,omitempty"` // in the phone's spam/blocked folder
	Deleted        bool          `json:"deleted,omitempty"`
	ReadOnly       bool          `json:"readOnly,omitempty"`
	LastMessageAt  time.Time     `json:"lastMessageAt"`
	LastMessageID  string        `json:"lastMessageId,omitempty"`
	Preview        string        `json:"preview,omitempty"`
	PreviewFromMe  bool          `json:"previewFromMe,omitempty"`
	OutgoingID     string        `json:"outgoingId,omitempty"`
	AvatarColor    string        `json:"avatarColor,omitempty"`
	GroupAvatarURL string        `json:"groupAvatarUrl,omitempty"`
	Participants   []Participant `json:"participants,omitempty"`
	simPayload     *gmproto.SIMPayload
	rawStatus      gmproto.ConversationStatus
}

type Media struct {
	ID              string `json:"id"`
	Name            string `json:"name,omitempty"`
	MimeType        string `json:"mimeType,omitempty"`
	Size            int64  `json:"size,omitempty"`
	Width           int64  `json:"width,omitempty"`
	Height          int64  `json:"height,omitempty"`
	ThumbnailID     string `json:"thumbnailId,omitempty"`
	Key             []byte `json:"key,omitempty"`
	ThumbnailKey    []byte `json:"thumbnailKey,omitempty"`
	ActionMessageID string `json:"actionMessageId,omitempty"`
}

type Reaction struct {
	Emoji          string   `json:"emoji"`
	ParticipantIDs []string `json:"participantIds"`
}

type MessageStatus string

const (
	StatusSending   MessageStatus = "sending"
	StatusSent      MessageStatus = "sent"
	StatusDelivered MessageStatus = "delivered"
	StatusRead      MessageStatus = "read"
	StatusFailed    MessageStatus = "failed"
	StatusReceived  MessageStatus = "received"
	StatusDeleted   MessageStatus = "deleted"
	StatusTombstone MessageStatus = "tombstone" // system/info line (e.g. "chat is now end-to-end encrypted")
	StatusOther     MessageStatus = "other"
)

type Message struct {
	ID             string        `json:"id"`
	ConversationID string        `json:"conversationId"`
	SenderID       string        `json:"senderId"`
	SenderName     string        `json:"senderName,omitempty"`
	FromMe         bool          `json:"fromMe"`
	Timestamp      time.Time     `json:"timestamp"`
	Text           string        `json:"text,omitempty"`
	Subject        string        `json:"subject,omitempty"`
	Media          []Media       `json:"media,omitempty"`
	Reactions      []Reaction    `json:"reactions,omitempty"`
	ReplyToID      string        `json:"replyToId,omitempty"`
	Status         MessageStatus `json:"status"`
	RawStatus      string        `json:"rawStatus"`
	Transport      string        `json:"transport"` // sms | mms | rcs
	E2EE           bool          `json:"e2ee,omitempty"`
	TmpID          string        `json:"tmpId,omitempty"`
}

func convertConversation(c *gmproto.Conversation) *Conversation {
	out := &Conversation{
		ID:             conversationID(c),
		Name:           c.GetName(),
		IsGroup:        c.GetIsGroupChat(),
		IsRCS:          c.GetType() == gmproto.ConversationType_RCS,
		Unread:         c.GetUnread(),
		Muted:          conversationMuted(c),
		Pinned:         c.GetPinned(),
		Archived:       isArchived(c.GetStatus()),
		Blocked:        c.GetStatus() == gmproto.ConversationStatus_SPAM_FOLDER || c.GetStatus() == gmproto.ConversationStatus_BLOCKED_FOLDER,
		Deleted:        isDeleted(c.GetStatus()),
		ReadOnly:       c.GetReadOnly(),
		LastMessageAt:  time.UnixMicro(c.GetLastMessageTimestamp()),
		LastMessageID:  c.GetLatestMessageID(),
		Preview:        c.GetLatestMessage().GetDisplayContent(),
		PreviewFromMe:  c.GetLatestMessage().GetFromMe() == 1,
		OutgoingID:     c.GetDefaultOutgoingID(),
		AvatarColor:    c.GetAvatarHexColor(),
		GroupAvatarURL: c.GetGroupAvatarURL(),
		simPayload:     c.GetSimCard().GetSIMData().GetSIMPayload(),
		rawStatus:      c.GetStatus(),
	}
	for _, p := range c.GetParticipants() {
		out.Participants = append(out.Participants, Participant{
			ID:        p.GetID().GetParticipantID(),
			Name:      p.GetFirstName(),
			FullName:  p.GetFullName(),
			Number:    p.GetID().GetNumber(),
			IsMe:      p.GetIsMe(),
			Color:     p.GetAvatarHexColor(),
			IsVisible: p.GetIsVisible(),
		})
	}
	return out
}

// conversationID is the conversation's id. Pushed updates for some chats
// (SMS short codes were the ones seen) leave the usual field empty and carry
// the id only in a second place, which is where the web client falls back to.
func conversationID(c *gmproto.Conversation) string {
	if id := c.GetConversationID(); id != "" {
		return id
	}
	return c.GetSomeKindOfGroupID().GetConversationID()
}

// isDeleted: a chat deleted on a phone with a trash folder is pushed as
// "in the trash", not "deleted".
func isDeleted(st gmproto.ConversationStatus) bool {
	return st == gmproto.ConversationStatus_DELETED || st == gmproto.ConversationStatus_TRASH_FOLDER
}

func convertStatus(s gmproto.MessageStatusType) MessageStatus {
	name := s.String()
	switch s {
	case gmproto.MessageStatusType_OUTGOING_COMPLETE:
		return StatusSent
	case gmproto.MessageStatusType_OUTGOING_DELIVERED:
		return StatusDelivered
	case gmproto.MessageStatusType_OUTGOING_DISPLAYED:
		return StatusRead
	case gmproto.MessageStatusType_MESSAGE_DELETED:
		return StatusDeleted
	}
	switch {
	case strings.Contains(name, "TOMBSTONE"):
		return StatusTombstone
	case strings.HasPrefix(name, "OUTGOING_FAILED") || strings.Contains(name, "FAILED"):
		return StatusFailed
	case strings.HasPrefix(name, "OUTGOING_"):
		return StatusSending
	case strings.HasPrefix(name, "INCOMING_"):
		return StatusReceived
	}
	return StatusOther
}

func transportOf(m *gmproto.Message) string {
	switch m.GetType() {
	case 1:
		return "sms"
	case 2, 3:
		return "mms"
	case 4:
		return "rcs"
	}
	return "unknown"
}

// mediaMIME is the attachment's type: what the sender said, else what the
// phone's format field says (some messages carry only that). The app picks
// its tile (picture, video, audio player, file) from it.
func mediaMIME(mc *gmproto.MediaContent) string {
	sent := strings.ToLower(strings.TrimSpace(mc.GetMimeType()))
	if sent != "" && sent != "application/octet-stream" {
		return sent
	}
	if byFormat := libgm.FormatToMediaType[mc.GetFormat()].Format; byFormat != "" {
		return byFormat
	}
	switch mc.GetFormat() {
	case gmproto.MediaFormats_AUDIO_UNSPECIFIED:
		return "audio/x-unknown"
	case gmproto.MediaFormats_VIDEO_UNSPECIFIED:
		return "video/x-unknown"
	case gmproto.MediaFormats_IMAGE_UNSPECIFIED:
		return "image/x-unknown"
	}
	return sent
}

func convertMedia(mc *gmproto.MediaContent, actionID string) Media {
	return Media{
		ID:              mc.GetMediaID(),
		Name:            mc.GetMediaName(),
		MimeType:        mediaMIME(mc),
		Size:            mc.GetSize(),
		Width:           mc.GetDimensions().GetWidth(),
		Height:          mc.GetDimensions().GetHeight(),
		ThumbnailID:     mc.GetThumbnailMediaID(),
		Key:             mc.GetDecryptionKey(),
		ThumbnailKey:    mc.GetThumbnailDecryptionKey(),
		ActionMessageID: actionID,
	}
}

func convertMessage(m *gmproto.Message) *Message {
	status := m.GetMessageStatus().GetStatus()
	statusName := status.String()
	out := &Message{
		ID:             m.GetMessageID(),
		ConversationID: m.GetConversationID(),
		SenderID:       m.GetParticipantID(),
		SenderName:     m.GetSenderParticipant().GetFullName(),
		FromMe:         m.GetSenderParticipant().GetIsMe() || strings.HasPrefix(statusName, "OUTGOING_"),
		Timestamp:      time.UnixMicro(m.GetTimestamp()),
		Subject:        m.GetSubject(),
		ReplyToID:      m.GetReplyMessage().GetMessageID(),
		Status:         convertStatus(status),
		RawStatus:      statusName,
		Transport:      transportOf(m),
		E2EE:           strings.Contains(statusName, "E2EE"),
		TmpID:          m.GetTmpID(),
	}
	var texts []string
	for _, info := range m.GetMessageInfo() {
		switch d := info.GetData().(type) {
		case *gmproto.MessageInfo_MessageContent:
			if t := d.MessageContent.GetContent(); t != "" {
				texts = append(texts, t)
			}
		case *gmproto.MessageInfo_MediaContent:
			out.Media = append(out.Media, convertMedia(d.MediaContent, info.GetActionMessageID()))
		case *gmproto.MessageInfo_LocationContent:
			if t := d.LocationContent.GetMessageContent().GetContent(); t != "" {
				texts = append(texts, t)
			}
		}
	}
	out.Text = strings.Join(texts, "\n")
	if out.Text == "" && out.Status == StatusTombstone {
		out.Text = m.GetMessageStatus().GetStatusText()
	}
	for _, r := range m.GetReactions() {
		out.Reactions = append(out.Reactions, Reaction{
			Emoji:          r.GetData().GetUnicode(),
			ParticipantIDs: r.GetParticipantIDs(),
		})
	}
	return out
}
