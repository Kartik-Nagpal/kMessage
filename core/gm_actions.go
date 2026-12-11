package kcore

import (
	"google.golang.org/protobuf/encoding/protowire"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

// Conversation actions (UpdateConversationRequest.action) that libgm's enum
// doesn't name. Read from messages.google.com's script and, where marked
// confirmed, recorded from the web client, sent by kcli and read back from
// the phone (2026-12-11). See docs/protocol-notes.md.
//
// Nothing in the app calls these yet; they are here for the rebuild.
const (
	ActionUnarchive  gmproto.ConversationActionStatus = 3  // confirmed
	ActionArchive    gmproto.ConversationActionStatus = 4  // confirmed
	ActionMute       gmproto.ConversationActionStatus = 5  // confirmed: Conversation field 7 becomes 1
	ActionUnmute     gmproto.ConversationActionStatus = 6  // confirmed: field 7 is cleared
	ActionReportSpam gmproto.ConversationActionStatus = 9  // from the script only
	ActionNotSpam    gmproto.ConversationActionStatus = 12 // from the script only
	ActionUndo       gmproto.ConversationActionStatus = 13 // from the script only; needs the token from the undone action's reply
	ActionMarkUnread gmproto.ConversationActionStatus = 14 // confirmed: fields 6 and 28 are set
	ActionTrash      gmproto.ConversationActionStatus = 15 // from the script only: delete, on phones that have a trash folder
)

// Conversation fields the phone sends that libgm's Conversation doesn't
// define (they arrive as unknown fields).
const (
	ConvFieldMuted = 7 // bool: present and 1 while the chat is muted
)

// conversationAction is the request the phone acts on: the action and the
// conversation, nothing else. (The web client also repeats the id, and for
// a 1:1 chat the number, in field 6; the phone doesn't need them.)
func conversationAction(convID string, action gmproto.ConversationActionStatus) *gmproto.UpdateConversationRequest {
	return &gmproto.UpdateConversationRequest{ConversationID: convID, Action: action}
}

// muteRequest mutes or unmutes a conversation on the phone.
func muteRequest(convID string, muted bool) *gmproto.UpdateConversationRequest {
	if muted {
		return conversationAction(convID, ActionMute)
	}
	return conversationAction(convID, ActionUnmute)
}

// markUnreadRequest marks a conversation unread on the phone. Reading it
// again is an ordinary MarkRead of its newest message.
func markUnreadRequest(convID string) *gmproto.UpdateConversationRequest {
	return conversationAction(convID, ActionMarkUnread)
}

// conversationMuted reports the phone's mute state for a conversation.
func conversationMuted(c *gmproto.Conversation) bool {
	v, ok := unknownVarint(c.ProtoReflect().GetUnknown(), ConvFieldMuted)
	return ok && v != 0
}

// unknownVarint finds a top-level varint field in a message's unknown bytes.
func unknownVarint(b []byte, field protowire.Number) (uint64, bool) {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return 0, false
		}
		b = b[n:]
		if num == field && typ == protowire.VarintType {
			v, m := protowire.ConsumeVarint(b)
			return v, m > 0
		}
		m := protowire.ConsumeFieldValue(num, typ, b)
		if m < 0 {
			return 0, false
		}
		b = b[m:]
	}
	return 0, false
}
