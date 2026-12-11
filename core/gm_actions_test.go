package kcore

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
