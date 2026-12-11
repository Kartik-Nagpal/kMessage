package gm

import (
	"testing"

	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

func TestConversationActionRequests(t *testing.T) {
	// As recorded from messages.google.com and reproduced with kcli: the
	// action number and the conversation, no conversation data.
	cases := []struct {
		req    *gmproto.UpdateConversationRequest
		action int32
	}{
		{muteRequest("42", true), 5},
		{muteRequest("42", false), 6},
		{markUnreadRequest("42"), 14},
		{conversationAction("42", ActionArchive), 4},
		{conversationAction("42", ActionUnarchive), 3},
	}
	for _, c := range cases {
		if int32(c.req.GetAction()) != c.action || c.req.GetConversationID() != "42" || c.req.GetData() != nil {
			t.Errorf("action %d: %v", c.action, c.req)
		}
	}
}

func TestConversationMuted(t *testing.T) {
	conv := &gmproto.Conversation{ConversationID: "42", Pinned: true}
	if conversationMuted(conv) {
		t.Error("a conversation without field 7 is not muted")
	}
	// The phone's copy of a muted chat: field 7 = 1, which libgm keeps as an
	// unknown field.
	b, _ := proto.Marshal(conv)
	b = protowire.AppendTag(b, 7, protowire.VarintType)
	b = protowire.AppendVarint(b, 1)
	var muted gmproto.Conversation
	if err := proto.Unmarshal(b, &muted); err != nil {
		t.Fatal(err)
	}
	if !conversationMuted(&muted) || !muted.GetPinned() {
		t.Errorf("muted=%v pinned=%v", conversationMuted(&muted), muted.GetPinned())
	}
}

// Findings from the protocol survey that change how a pushed conversation is
// read (docs/protocol-notes.md).
func TestConvertConversationSurveyFindings(t *testing.T) {
	// Some pushed updates carry the id only in the second place.
	c := convertConversation(&gmproto.Conversation{
		SomeKindOfGroupID: &gmproto.SomeKindOfGroupID{ConversationID: "c-31"},
		Status:            gmproto.ConversationStatus_TRASH_FOLDER,
	})
	if c.ID != "c-31" {
		t.Errorf("id fallback: got %q", c.ID)
	}
	// A chat deleted on a phone with a trash folder arrives as "in the trash".
	if !c.Deleted {
		t.Error("a chat in the trash folder should count as deleted")
	}
	if c := convertConversation(&gmproto.Conversation{ConversationID: "c1", SomeKindOfGroupID: &gmproto.SomeKindOfGroupID{ConversationID: "other"}}); c.ID != "c1" || c.Deleted || c.Muted {
		t.Errorf("the usual id wins and nothing else is set: %+v", c)
	}
	// Mute is reported in field 7, which libgm doesn't define.
	muted := &gmproto.Conversation{ConversationID: "c1"}
	muted.ProtoReflect().SetUnknown(protowire.AppendVarint(protowire.AppendTag(nil, ConvFieldMuted, protowire.VarintType), 1))
	if !convertConversation(muted).Muted {
		t.Error("field 7 = 1 should read as muted")
	}
}
