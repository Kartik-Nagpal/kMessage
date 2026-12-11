package gmraw

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"go.mau.fi/util/pblite"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/crypto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

// Decoded is one request the web client sent, or one item it received.
type Decoded struct {
	Outgoing  bool
	Kind      string // "rpc", or for long-poll items without data: ack | heartbeat | startRead | unknown
	Action    gmproto.ActionType
	RequestID string // the id a response is matched by
	SessionID string // outgoing only
	Channel   string // MessageType: BUGLE_MESSAGE, BUGLE_ANNOTATION, ...
	Route     string // incoming only
	Encrypted bool
	// NotActive is RPCMessageData field 9 on a response: the web client
	// reads it as "session preempted (not the active client)".
	NotActive bool
	Payload   []byte // decrypted request or response body
	TypeName  string // gmproto message libgm uses for this action, if any
	// Unknown lists payload fields that the libgm message doesn't define.
	Unknown []Field
}

// requestTypes maps an action to the request message libgm defines for it
// (as libgm's manualdecrypt tool does).
var requestTypes = map[gmproto.ActionType]proto.Message{
	gmproto.ActionType_LIST_CONVERSATIONS:         &gmproto.ListConversationsRequest{},
	gmproto.ActionType_NOTIFY_DITTO_ACTIVITY:      &gmproto.NotifyDittoActivityRequest{},
	gmproto.ActionType_GET_CONVERSATION_TYPE:      &gmproto.GetConversationTypeRequest{},
	gmproto.ActionType_GET_CONVERSATION:           &gmproto.GetConversationRequest{},
	gmproto.ActionType_LIST_MESSAGES:              &gmproto.ListMessagesRequest{},
	gmproto.ActionType_SEND_MESSAGE:               &gmproto.SendMessageRequest{},
	gmproto.ActionType_SEND_REACTION:              &gmproto.SendReactionRequest{},
	gmproto.ActionType_DELETE_MESSAGE:             &gmproto.DeleteMessageRequest{},
	gmproto.ActionType_GET_PARTICIPANTS_THUMBNAIL: &gmproto.GetThumbnailRequest{},
	gmproto.ActionType_GET_CONTACTS_THUMBNAIL:     &gmproto.GetThumbnailRequest{},
	gmproto.ActionType_LIST_CONTACTS:              &gmproto.ListContactsRequest{},
	gmproto.ActionType_LIST_TOP_CONTACTS:          &gmproto.ListTopContactsRequest{},
	gmproto.ActionType_GET_OR_CREATE_CONVERSATION: &gmproto.GetOrCreateConversationRequest{},
	gmproto.ActionType_UPDATE_CONVERSATION:        &gmproto.UpdateConversationRequest{},
	gmproto.ActionType_RESEND_MESSAGE:             &gmproto.ResendMessageRequest{},
	gmproto.ActionType_TYPING_UPDATES:             &gmproto.TypingUpdateRequest{},
	gmproto.ActionType_GET_FULL_SIZE_IMAGE:        &gmproto.GetFullSizeImageRequest{},
	gmproto.ActionType_SETTINGS_UPDATE:            &gmproto.SettingsUpdateRequest{},
	gmproto.ActionType_GET_UPDATES:                &gmproto.GetUpdatesRequest{},
	gmproto.ActionType_PRE_FETCH_CONTACTS:         &gmproto.PreFetchContactsRequest{},
	gmproto.ActionType_MESSAGE_READ:               &gmproto.MessageReadRequest{},
}

var responseTypes = libgm.GetResponseTypeMap()

// ResponseType is the message libgm decodes a response to action into.
func ResponseType(a gmproto.ActionType) proto.Message { return responseTypes[a] }

// DecodeOutgoing decodes the body of a Messaging/SendMessage request (pblite
// JSON of OutgoingRPCMessage), decrypting its payload with the page's keys.
func DecodeOutgoing(body []byte, keys *crypto.AESCTRHelper) (*Decoded, error) {
	var orm gmproto.OutgoingRPCMessage
	if err := pblite.Unmarshal(body, &orm); err != nil {
		return nil, fmt.Errorf("not an OutgoingRPCMessage: %w", err)
	}
	if orm.Data == nil {
		return nil, errors.New("request has no data")
	}
	var ord gmproto.OutgoingRPCData
	if err := proto.Unmarshal(orm.Data.MessageData, &ord); err != nil {
		return nil, fmt.Errorf("bad OutgoingRPCData: %w", err)
	}
	d := &Decoded{
		Outgoing:  true,
		Kind:      "rpc",
		Action:    ord.Action,
		RequestID: ord.RequestID,
		SessionID: ord.SessionID,
		Channel:   orm.Data.GetMessageTypeData().GetMessageType().String(),
	}
	switch {
	case ord.EncryptedProtoData != nil:
		d.Encrypted = true
		plain, err := keys.Decrypt(ord.EncryptedProtoData)
		if err != nil {
			return d, fmt.Errorf("decrypt %s request (wrong keys?): %w", ord.Action, err)
		}
		d.Payload = plain
	default:
		d.Payload = ord.UnencryptedProtoData
	}
	d.describe(requestTypes[ord.Action])
	return d, nil
}

// DecodeIncoming decodes one item of a Messaging/ReceiveMessages stream
// (pblite JSON of LongPollingPayload).
func DecodeIncoming(item []byte, keys *crypto.AESCTRHelper) (*Decoded, error) {
	var lpp gmproto.LongPollingPayload
	if err := pblite.Unmarshal(item, &lpp); err != nil {
		return nil, fmt.Errorf("not a LongPollingPayload: %w", err)
	}
	if lpp.Data == nil {
		d := &Decoded{Kind: "unknown"}
		switch {
		case lpp.Ack != nil:
			d.Kind = fmt.Sprintf("ack count=%d", lpp.Ack.GetCount())
		case lpp.Heartbeat != nil:
			d.Kind = "heartbeat"
		case lpp.StartRead != nil:
			d.Kind = "startRead"
		}
		return d, nil
	}
	return DecodeRPCMessageData(lpp.Data.MessageData, lpp.Data.MessageType.String(), lpp.Data.BugleRoute.String(), keys)
}

// DecodeRPCMessageData decodes the inner RPCMessageData of an incoming
// message (what libgm logs as evt_data for a response nobody asked for).
func DecodeRPCMessageData(data []byte, channel, route string, keys *crypto.AESCTRHelper) (*Decoded, error) {
	var ird gmproto.RPCMessageData
	if err := proto.Unmarshal(data, &ird); err != nil {
		return nil, fmt.Errorf("bad RPCMessageData: %w", err)
	}
	d := &Decoded{
		Kind:      "rpc",
		Action:    ird.Action,
		RequestID: ird.SessionID,
		Channel:   channel,
		Route:     route,
		NotActive: ird.Bool3,
	}
	enc := ird.EncryptedData
	if enc == nil {
		enc = ird.EncryptedData2
	}
	if enc != nil {
		d.Encrypted = true
		plain, err := keys.Decrypt(enc)
		if err != nil {
			return d, fmt.Errorf("decrypt %s response (wrong keys?): %w", ird.Action, err)
		}
		d.Payload = plain
	} else {
		d.Payload = ird.UnencryptedData
	}
	d.describe(responseTypes[ird.Action])
	return d, nil
}

func (d *Decoded) describe(typ proto.Message) {
	if typ == nil || d.Payload == nil {
		return
	}
	msg := typ.ProtoReflect().New().Interface()
	if err := proto.Unmarshal(d.Payload, msg); err != nil {
		return
	}
	d.TypeName = string(msg.ProtoReflect().Descriptor().FullName())
	d.Unknown = UnknownFields(msg, Options{Redact: true})
}

// Header is a one-line summary.
func (d *Decoded) Header() string {
	if d.Kind != "rpc" {
		return "<- " + d.Kind
	}
	dir := "<-"
	if d.Outgoing {
		dir = "->"
	}
	s := fmt.Sprintf("%s %s (%d) id=%s", dir, d.Action, int32(d.Action), short(d.RequestID))
	if d.Outgoing && d.SessionID != "" {
		if d.SessionID == d.RequestID {
			s += " session=same-as-id"
		} else {
			s += " session=" + short(d.SessionID)
		}
	}
	if d.Channel != "" && d.Channel != "BUGLE_MESSAGE" {
		s += " channel=" + d.Channel
	}
	if !d.Encrypted {
		s += " unencrypted"
	}
	if d.NotActive {
		s += " NOT-ACTIVE"
	}
	if d.TypeName != "" {
		s += " as " + strings.TrimPrefix(d.TypeName, "client.")
	}
	return s
}

func short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// UnknownFields lists, with full paths, the fields in msg (at any depth)
// that its libgm definition doesn't declare.
func UnknownFields(msg proto.Message, o Options) []Field {
	var out []Field
	collectUnknown(msg.ProtoReflect(), "", o, &out)
	return out
}

// SplitStream splits the text of a ReceiveMessages response ("[[item,item,"
// possibly cut off mid-item) into its complete items.
func SplitStream(body []byte) [][]byte {
	var items [][]byte
	depth, start := 0, -1
	inStr, esc := false, false
	for i, c := range body {
		if inStr {
			switch {
			case esc:
				esc = false
			case c == '\\':
				esc = true
			case c == '"':
				inStr = false
			}
			continue
		}
		switch c {
		case '"':
			inStr = true
		case '[':
			depth++
			if depth == 3 {
				start = i
			}
		case ']':
			if depth == 3 && start >= 0 {
				item := body[start : i+1]
				if json.Valid(item) {
					items = append(items, item)
				}
				start = -1
			}
			depth--
		}
	}
	return items
}
