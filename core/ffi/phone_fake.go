//go:build kcoretest

package main

// The test build: the library with a phone that isn't there. The app runs
// exactly as usual (same engine, same database code, same calls), but
// nothing it does can reach a person: there is no connection to Google
// Messages in this build at all. Sending, killing the app mid-send, the
// offline queue, scheduled messages and Try Again can all be tried by hand.
//
// It keeps its data in "<data dir>-fake", so it can never open real data.
//
// The call "_fake" scripts the phone:
//
//	{"op":"receive","convId":"c1","text":"hi"}      a message arrives
//	{"op":"state","state":"disconnected"}           connected | disconnected | inactive | signed_out
//	{"op":"knobs","echoDelayMs":2000,"sendHangs":true,…}
//	{"op":"failNext","method":"SendText","error":"no service"}
//	{"op":"typing","convId":"c1","typing":true}
//	{"op":"update","convId":"c1","unread":true,"muted":false,"archived":false,"deleted":false}
//	{"op":"calls"}                                   what the engine asked the phone so far

import (
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/gm"
	"kmessage/core/gm/gmfake"
)

const fakePhone = true

var fake *gmfake.Phone

func dataDirFor(dir string) string { return dir + "-fake" }

// A 1x1 PNG, for the chats' pictures.
var pixel = []byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0x0d, 'I', 'H', 'D', 'R', 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 0x1f, 0x15, 0xc4,
	0x89, 0, 0, 0, 0x0d, 'I', 'D', 'A', 'T', 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0, 0x1f, 0, 5, 0, 1, 0xff, 0x89, 0x99, 0x3d, 0x1d, 0, 0, 0, 0,
	'I', 'E', 'N', 'D', 0xae, 0x42, 0x60, 0x82}

func newPhone(string, zerolog.Logger) gm.Client {
	p := gmfake.New()
	p.EchoDelay = 800 * time.Millisecond
	p.AcceptDelay = 300 * time.Millisecond
	now := time.Now()
	person := func(id, name, number string) []gm.Participant {
		return []gm.Participant{
			{ID: "me", Name: "Me", IsMe: true, IsVisible: true},
			{ID: id, Name: name, FullName: name, Number: number, IsVisible: true},
		}
	}
	p.AddChat(gm.Conversation{ID: "c1", Name: "Ada Lovelace", IsRCS: true, Pinned: true, LastMessageAt: now.Add(-10 * time.Second), Participants: person("p1", "Ada Lovelace", "+15550100")})
	p.AddChat(gm.Conversation{ID: "c2", Name: "Book club", IsRCS: true, IsGroup: true, LastMessageAt: now.Add(-time.Hour), Participants: append(person("p2", "Grace Hopper", "+15550101"), gm.Participant{ID: "p3", Name: "Alan", FullName: "Alan Turing", Number: "+15550102", IsVisible: true})})
	p.AddChat(gm.Conversation{ID: "c3", Name: "Pharmacy", LastMessageAt: now.Add(-26 * time.Hour), Participants: person("p4", "Pharmacy", "55512")})
	p.AddChat(gm.Conversation{ID: "c4", Name: "Old landlord", IsRCS: true, Archived: true, LastMessageAt: now.Add(-90 * 24 * time.Hour), Participants: person("p5", "Old landlord", "+15550103")})
	p.AddChat(gm.Conversation{ID: "c5", Name: "Long history", IsRCS: true, Muted: true, LastMessageAt: now.Add(-2 * time.Hour), Participants: person("p6", "Long history", "+15550104")})
	for i := 600; i >= 1; i-- {
		p.AddMessages(gm.Message{ConversationID: "c5", SenderID: "p6", FromMe: i%3 == 0, Text: fmt.Sprintf("message number %d of a long conversation", 601-i),
			Timestamp: now.Add(-2*time.Hour - time.Duration(i)*time.Minute), Status: map[bool]gm.MessageStatus{true: gm.StatusRead, false: gm.StatusReceived}[i%3 == 0]})
	}
	p.AddMessages(
		// The first chat's messages are always "just now": a second start of
		// the test app (after half a minute) finds them newer than anything
		// it has announced, which is how a background wake-up is tried out.
		gm.Message{ConversationID: "c1", SenderID: "p1", Text: "Are we still on for Thursday?", Timestamp: now.Add(-30 * time.Second)},
		gm.Message{ConversationID: "c1", SenderID: "me", FromMe: true, Text: "Yes! 7 at the usual place", Status: gm.StatusDelivered, Timestamp: now.Add(-20 * time.Second)},
		gm.Message{ConversationID: "c1", SenderID: "p1", Timestamp: now.Add(-10 * time.Second), Media: []gm.Media{{ID: "pic1", Key: []byte("k"), Name: "menu.png", MimeType: "image/png", Size: int64(len(pixel)), Width: 1, Height: 1}}},
		gm.Message{ConversationID: "c2", SenderID: "p2", SenderName: "Grace Hopper", Text: "Next up: The Difference Engine", Timestamp: now.Add(-time.Hour)},
		gm.Message{ConversationID: "c3", SenderID: "p4", Text: "Your prescription is ready for pickup.", Transport: "sms", Timestamp: now.Add(-26 * time.Hour)},
		gm.Message{ConversationID: "c4", SenderID: "p5", Text: "Deposit returned. All the best!", Timestamp: now.Add(-90 * 24 * time.Hour)},
	)
	// Only the first chat starts unread.
	for _, id := range []string{"c1", "c2", "c3", "c4", "c5"} {
		p.Update(id, func(c *gm.Conversation) { c.Unread = id == "c1" })
	}
	p.Files["pic1"] = pixel
	p.Thumbs["p1"] = pixel
	p.Contacts = []gm.Contact{{Name: "Ada Lovelace", Number: "+15550100", ParticipantID: "p1"}, {Name: "Charles Babbage", Number: "+15550199"}}
	p.TopContacts = p.Contacts[:1]
	fake = p
	return p
}

type fakeOp struct {
	Op     string `json:"op"`
	ConvID string `json:"convId"`
	Text   string `json:"text"`
	State  string `json:"state"`
	Method string `json:"method"`
	Error  string `json:"error"`
	Typing bool   `json:"typing"`

	EchoDelayMs   *int  `json:"echoDelayMs"`
	AcceptDelayMs *int  `json:"acceptDelayMs"`
	ListDelayMs   *int  `json:"listDelayMs"`
	SendHangs     *bool `json:"sendHangs"`
	SendLost      *bool `json:"sendLost"`
	SendVanishes  *bool `json:"sendVanishes"`
	NoTmpID       *bool `json:"noTmpId"`
	IgnoreActions *bool `json:"ignoreActions"`
	Silent        *bool `json:"silent"`

	Unread   *bool `json:"unread"`
	Muted    *bool `json:"muted"`
	Archived *bool `json:"archived"`
	Deleted  *bool `json:"deleted"`
}

func control(method string, raw json.RawMessage) (api.Response, bool) {
	if method != "_fake" {
		return api.Response{}, false
	}
	var op fakeOp
	if err := json.Unmarshal(raw, &op); err != nil {
		return api.Response{Code: api.ErrInvalid, Error: err.Error()}, true
	}
	ms := func(v *int, dst *time.Duration) {
		if v != nil {
			*dst = time.Duration(*v) * time.Millisecond
		}
	}
	flag := func(v *bool, dst *bool) {
		if v != nil {
			*dst = *v
		}
	}
	var result any = map[string]any{}
	switch op.Op {
	case "receive":
		m := fake.Receive(gm.Message{ConversationID: op.ConvID, SenderID: "p-" + op.ConvID, Text: op.Text, Timestamp: time.Now()})
		result = map[string]any{"id": m.ID}
	case "state":
		states := map[string]gm.ConnState{"connected": gm.StateConnected, "disconnected": gm.StateDisconnected,
			"inactive": gm.StateBrowserInactive, "signed_out": gm.StateReauthRequired}
		s, ok := states[op.State]
		if !ok {
			return api.Response{Code: api.ErrInvalid, Error: "no such state: " + op.State}, true
		}
		detail := ""
		if s == gm.StateBrowserInactive {
			detail = "BROWSER_INACTIVE"
		}
		fake.SetState(s, detail)
	case "knobs":
		ms(op.EchoDelayMs, &fake.EchoDelay)
		ms(op.AcceptDelayMs, &fake.AcceptDelay)
		ms(op.ListDelayMs, &fake.ListDelay)
		flag(op.SendHangs, &fake.SendHangs)
		flag(op.SendLost, &fake.SendLost)
		flag(op.SendVanishes, &fake.SendVanishes)
		flag(op.NoTmpID, &fake.NoTmpID)
		flag(op.IgnoreActions, &fake.IgnoreActions)
		flag(op.Silent, &fake.Silent)
	case "failNext":
		fake.FailNext(op.Method, errors.New(op.Error))
	case "typing":
		fake.Push(gm.Event{Kind: gm.EvTyping, Typing: &gm.Typing{ConversationID: op.ConvID, Typing: op.Typing}})
	case "update":
		if fake.Chat(op.ConvID) == nil {
			return api.Response{Code: api.ErrNotFound, Error: "no such chat on the fake phone"}, true
		}
		fake.Update(op.ConvID, func(c *gm.Conversation) {
			flag(op.Unread, &c.Unread)
			flag(op.Muted, &c.Muted)
			flag(op.Archived, &c.Archived)
			flag(op.Deleted, &c.Deleted)
		})
	case "calls":
		var names []string
		for _, c := range fake.Calls() {
			names = append(names, c.Method)
		}
		result = map[string]any{"calls": names}
	default:
		return api.Response{Code: api.ErrInvalid, Error: "no such fake op: " + op.Op}, true
	}
	return api.Response{OK: true, Result: result}, true
}
