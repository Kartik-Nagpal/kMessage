package gmraw

import (
	"strings"
	"testing"

	"go.mau.fi/util/pblite"
	"google.golang.org/protobuf/encoding/protowire"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/crypto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

func TestDumpShowsUnknownAndNestedFields(t *testing.T) {
	var inner []byte
	inner = protowire.AppendTag(inner, 3, protowire.BytesType)
	inner = protowire.AppendString(inner, "Hello there")
	var b []byte
	b = protowire.AppendTag(b, 7, protowire.VarintType)
	b = protowire.AppendVarint(b, 1)
	b = protowire.AppendTag(b, 20, protowire.BytesType)
	b = protowire.AppendBytes(b, inner)
	b = protowire.AppendTag(b, 20, protowire.BytesType)
	b = protowire.AppendBytes(b, inner)
	b = protowire.AppendTag(b, 37, protowire.BytesType)
	b = protowire.AppendBytes(b, []byte{1})

	got := Dump(b, Options{})
	for _, want := range []string{"7 varint 1\n", `20[0].3 str "Hello there"`, `20[1].3 str "Hello there"`, "37 bytes 01\n"} {
		if !strings.Contains(got, want) {
			t.Errorf("dump lacks %q:\n%s", want, got)
		}
	}
	red := Dump(b, Options{Redact: true})
	if strings.Contains(red, "Hello") || !strings.Contains(red, "20[0].3 str <11 chars>") {
		t.Errorf("redacted dump:\n%s", red)
	}
}

func TestDiff(t *testing.T) {
	a := []Field{{"6", "varint", "0"}, {"12", "varint", "1"}, {"28", "varint", "5"}}
	b := []Field{{"6", "varint", "1"}, {"12", "varint", "1"}, {"26", "varint", "1"}}
	got := strings.Join(Diff(a, b), "\n")
	want := "+ 26 varint 1\n- 28 varint 5\n~ 6 varint 0 -> varint 1"
	if got != want {
		t.Errorf("diff:\n%s\nwant:\n%s", got, want)
	}
}

// A request built and encrypted the way libgm (and the web client) does
// decodes back to its action, ids and payload.
func TestDecodeOutgoingRoundTrip(t *testing.T) {
	keys := crypto.NewAESCTRHelper()
	req := &gmproto.UpdateConversationRequest{ConversationID: "42", Action: 4}
	plain, _ := proto.Marshal(req)
	// A field libgm doesn't define, to check it is reported.
	plain = protowire.AppendTag(plain, 11, protowire.VarintType)
	plain = protowire.AppendVarint(plain, 9)
	enc, err := keys.Encrypt(plain)
	if err != nil {
		t.Fatal(err)
	}
	data, _ := proto.Marshal(&gmproto.OutgoingRPCData{
		RequestID: "req-1", Action: gmproto.ActionType_UPDATE_CONVERSATION, EncryptedProtoData: enc, SessionID: "sess-1",
	})
	body, err := pblite.Marshal(&gmproto.OutgoingRPCMessage{
		Data: &gmproto.OutgoingRPCMessage_Data{
			RequestID:   "req-1",
			BugleRoute:  gmproto.BugleRoute_DataEvent,
			MessageData: data,
			MessageTypeData: &gmproto.OutgoingRPCMessage_Data_Type{
				MessageType: gmproto.MessageType_BUGLE_MESSAGE,
			},
		},
	})
	if err != nil {
		t.Fatal(err)
	}

	d, err := DecodeOutgoing(body, keys)
	if err != nil {
		t.Fatal(err)
	}
	if d.Action != gmproto.ActionType_UPDATE_CONVERSATION || d.RequestID != "req-1" || d.SessionID != "sess-1" || !d.Encrypted {
		t.Errorf("decoded %+v", d)
	}
	if d.TypeName != "client.UpdateConversationRequest" {
		t.Errorf("type %q", d.TypeName)
	}
	if len(d.Unknown) != 1 || d.Unknown[0].String() != "11 varint 9" {
		t.Errorf("unknown fields %v", d.Unknown)
	}
	if got := Dump(d.Payload, Options{Redact: true}); !strings.Contains(got, "2 varint 4\n") || !strings.Contains(got, "3 str <2 chars>") {
		t.Errorf("payload dump:\n%s", got)
	}

	other := crypto.NewAESCTRHelper()
	if _, err := DecodeOutgoing(body, other); err == nil {
		t.Error("decoding with the wrong keys should fail")
	}
}

func TestDecodeIncomingAndSplitStream(t *testing.T) {
	keys := crypto.NewAESCTRHelper()
	plain, _ := proto.Marshal(&gmproto.UpdateConversationResponse{Success: true})
	enc, _ := keys.Encrypt(plain)
	data, _ := proto.Marshal(&gmproto.RPCMessageData{
		SessionID: "req-1", Action: gmproto.ActionType_UPDATE_CONVERSATION, EncryptedData: enc, Bool3: true,
	})
	item, err := pblite.Marshal(&gmproto.LongPollingPayload{
		Data: &gmproto.IncomingRPCMessage{
			ResponseID: "resp-1", BugleRoute: gmproto.BugleRoute_DataEvent,
			MessageType: gmproto.MessageType_BUGLE_MESSAGE, MessageData: data,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	hb, _ := pblite.Marshal(&gmproto.LongPollingPayload{Heartbeat: &gmproto.EmptyArr{}})

	// As it arrives: an open outer array, items, and a last one cut short.
	stream := "[[" + string(hb) + "," + string(item) + "," + string(item[:len(item)/2])
	items := SplitStream([]byte(stream))
	if len(items) != 2 {
		t.Fatalf("got %d items", len(items))
	}
	d0, err := DecodeIncoming(items[0], keys)
	if err != nil || d0.Kind != "heartbeat" {
		t.Errorf("first item: %+v %v", d0, err)
	}
	d, err := DecodeIncoming(items[1], keys)
	if err != nil {
		t.Fatal(err)
	}
	if d.Action != gmproto.ActionType_UPDATE_CONVERSATION || d.RequestID != "req-1" || !d.NotActive || d.Outgoing {
		t.Errorf("decoded %+v", d)
	}
	if !strings.Contains(d.Header(), "NOT-ACTIVE") || !strings.Contains(d.Header(), "UpdateConversationResponse") {
		t.Errorf("header %q", d.Header())
	}
}

func TestUnknownFieldsNested(t *testing.T) {
	conv := &gmproto.Conversation{ConversationID: "1", Pinned: true}
	b, _ := proto.Marshal(conv)
	b = protowire.AppendTag(b, 7, protowire.VarintType)
	b = protowire.AppendVarint(b, 1)
	list, _ := proto.Marshal(&gmproto.ListConversationsResponse{})
	list = protowire.AppendTag(list, 2, protowire.BytesType)
	list = protowire.AppendBytes(list, b)

	var resp gmproto.ListConversationsResponse
	if err := proto.Unmarshal(list, &resp); err != nil {
		t.Fatal(err)
	}
	got := UnknownFields(&resp, Options{})
	if len(got) != 1 || got[0].String() != "2[0].7 varint 1" {
		t.Errorf("unknown: %v", got)
	}
}
