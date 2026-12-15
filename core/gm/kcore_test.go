package gm

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"testing"

	"github.com/rs/zerolog"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"
)

func TestParseCookiesFlat(t *testing.T) {
	c, err := ParseCookies([]byte(`{"SID":"a","HSID":"b","SSID":"c","APISID":"d","SAPISID":"e","OSID":"f"}`))
	if err != nil {
		t.Fatal(err)
	}
	if c["OSID"] != "f" || c["SAPISID"] != "e" {
		t.Fatalf("unexpected %v", c)
	}
}

func TestParseCookiesEditorArray(t *testing.T) {
	data := `[
	 {"name":"SID","value":"a","domain":".google.com"},
	 {"name":"HSID","value":"b","domain":".google.com"},
	 {"name":"SSID","value":"c","domain":".google.com"},
	 {"name":"APISID","value":"d","domain":".google.com"},
	 {"name":"SAPISID","value":"e","domain":".google.com"},
	 {"name":"OSID","value":"msg","domain":"messages.google.com"},
	 {"name":"SID","value":"evil","domain":".example.com"}
	]`
	c, err := ParseCookies([]byte(data))
	if err != nil {
		t.Fatal(err)
	}
	if c["SID"] != "a" {
		t.Fatalf("non-google cookie leaked in: %v", c["SID"])
	}
	if c["OSID"] != "msg" {
		t.Fatalf("subdomain cookie missing: %v", c)
	}
}

func TestParseCookiesMissing(t *testing.T) {
	if _, err := ParseCookies([]byte(`{"SID":"a"}`)); err == nil {
		t.Fatal("expected missing-cookie error")
	}
}

func TestSessionStoreRoundTrip(t *testing.T) {
	s := NewSessionStore(t.TempDir())
	if _, err := s.Load(); err != ErrNoSession {
		t.Fatalf("want ErrNoSession, got %v", err)
	}
	ad := libgm.NewAuthData()
	ad.SetCookies(map[string]string{"SID": "x"})
	if err := s.Save(ad); err != nil {
		t.Fatal(err)
	}
	got, err := s.Load()
	if err != nil {
		t.Fatal(err)
	}
	if got.Cookies["SID"] != "x" || got.RefreshKey == nil {
		t.Fatalf("round trip lost data: %+v", got)
	}
}

func TestConvertMessage(t *testing.T) {
	m := convertMessage(&gmproto.Message{
		MessageID:      "42",
		ConversationID: "7",
		ParticipantID:  "3",
		Timestamp:      1_700_000_000_000_000, // micros
		Type:           4,
		TmpID:          "tmp_1",
		MessageStatus:  &gmproto.MessageStatus{Status: gmproto.MessageStatusType_OUTGOING_DELIVERED},
		MessageInfo: []*gmproto.MessageInfo{
			{Data: &gmproto.MessageInfo_MessageContent{MessageContent: &gmproto.MessageContent{Content: "hi"}}},
			{Data: &gmproto.MessageInfo_MediaContent{MediaContent: &gmproto.MediaContent{MediaID: "m1", MimeType: "image/jpeg"}}},
		},
		Reactions:    []*gmproto.ReactionEntry{{Data: &gmproto.ReactionData{Unicode: "❤️"}, ParticipantIDs: []string{"5"}}},
		ReplyMessage: &gmproto.ReplyMessage{MessageID: "41"},
	})
	if m.Text != "hi" || len(m.Media) != 1 || m.Media[0].MimeType != "image/jpeg" {
		t.Fatalf("content: %+v", m)
	}
	if !m.FromMe || m.Status != StatusDelivered || m.Transport != "rcs" {
		t.Fatalf("status/transport: fromMe=%v status=%s transport=%s", m.FromMe, m.Status, m.Transport)
	}
	if m.Timestamp.Year() != 2023 || m.ReplyToID != "41" || m.Reactions[0].Emoji != "❤️" {
		t.Fatalf("meta: %+v", m)
	}
}

func TestConvertStatus(t *testing.T) {
	cases := map[gmproto.MessageStatusType]MessageStatus{
		gmproto.MessageStatusType_OUTGOING_COMPLETE:                                    StatusSent,
		gmproto.MessageStatusType_OUTGOING_DISPLAYED:                                   StatusRead,
		gmproto.MessageStatusType_INCOMING_COMPLETE:                                    StatusReceived,
		gmproto.MessageStatusType_MESSAGE_DELETED:                                      StatusDeleted,
		gmproto.MessageStatusType_MESSAGE_STATUS_TOMBSTONE_PROTOCOL_SWITCH_RCS_TO_E2EE: StatusTombstone,
	}
	for in, want := range cases {
		if got := convertStatus(in); got != want {
			t.Errorf("%s: got %s want %s", in, got, want)
		}
	}
}

func TestConvertConversation(t *testing.T) {
	c := convertConversation(&gmproto.Conversation{
		ConversationID:    "7",
		Name:              "Alex",
		Type:              gmproto.ConversationType_RCS,
		Pinned:            true,
		Status:            gmproto.ConversationStatus_ARCHIVED,
		DefaultOutgoingID: "1",
		LatestMessage:     &gmproto.LatestMessage{DisplayContent: "yo", FromMe: 1},
		Participants: []*gmproto.Participant{
			{ID: &gmproto.SmallInfo{ParticipantID: "1", Number: "+15550001"}, IsMe: true},
			{ID: &gmproto.SmallInfo{ParticipantID: "2", Number: "+15550002"}, FullName: "Alex Doe"},
		},
	})
	if !c.IsRCS || !c.Pinned || !c.Archived || c.Preview != "yo" || !c.PreviewFromMe || len(c.Participants) != 2 {
		t.Fatalf("%+v", c)
	}
}

func TestCursorRoundTrip(t *testing.T) {
	if fromProtoCursor(nil) != nil || fromProtoCursor(&gmproto.Cursor{}) != nil {
		t.Fatal("empty cursor should be nil (end of history)")
	}
	c := fromProtoCursor(&gmproto.Cursor{LastItemID: "9", LastItemTimestamp: 5})
	if p := c.proto(); p.LastItemID != "9" || p.LastItemTimestamp != 5 {
		t.Fatal("round trip")
	}
}

func TestCleanPhoneNumber(t *testing.T) {
	for in, want := range map[string]string{
		"+1 (555) 123-4567": "+15551234567",
		" 555.333.0003 ":    "5553330003",
		"611":               "611",
	} {
		if got, err := CleanPhoneNumber(in); err != nil || got != want {
			t.Errorf("CleanPhoneNumber(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
	for _, bad := range []string{"", "12", "555-CALL-NOW", "1+2", "bob"} {
		if _, err := CleanPhoneNumber(bad); err == nil {
			t.Errorf("CleanPhoneNumber(%q) should fail", bad)
		}
	}
}

func TestBuildSendTmpID(t *testing.T) {
	c := New(t.TempDir(), zerolog.Nop())
	c.convs["c"] = &Conversation{ID: "c", OutgoingID: "me"}

	// The app's tmpId is used as is, in every field the phone may echo.
	req, err := c.buildSend(context.Background(), "c", SendOptions{TmpID: "11111111-2222-4333-8444-555555555555"})
	if err != nil {
		t.Fatal(err)
	}
	for _, got := range []string{req.TmpID, req.MessagePayload.TmpID, req.MessagePayload.TmpID2} {
		if got != "11111111-2222-4333-8444-555555555555" {
			t.Fatalf("tmpId = %q", got)
		}
	}

	// Without one (kcli), a fresh one is generated.
	req, err = c.buildSend(context.Background(), "c", SendOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if req.TmpID == "" || req.TmpID != req.MessagePayload.TmpID {
		t.Fatalf("generated tmpId = %q / %q", req.TmpID, req.MessagePayload.TmpID)
	}
}

func TestFileMIME(t *testing.T) {
	png := []byte("\x89PNG\r\n\x1a\n")
	for _, c := range []struct{ path, given, want string }{
		// The app's type wins: a downloaded voice clip must not go out as video.
		{"clip.mp4", "audio/mp4", "audio/mp4"},
		{"clip.amr", "Audio/AMR ", "audio/amr"},
		// No usable type given: by extension, then by content.
		{"photo.png", "", "image/png"},
		{"photo.png", "application/octet-stream", "image/png"},
		{"noext", "", "image/png"},
	} {
		if got := fileMIME(c.path, png, c.given); got != c.want {
			t.Errorf("fileMIME(%q, given %q) = %q, want %q", c.path, c.given, got, c.want)
		}
	}
}

func TestMediaMIME(t *testing.T) {
	for _, c := range []struct {
		sent   string
		format gmproto.MediaFormats
		want   string
	}{
		{"audio/mp4", gmproto.MediaFormats_AUDIO_MP4, "audio/mp4"},
		{"Audio/AMR", 0, "audio/amr"},
		// Nothing usable from the sender: the phone's format decides.
		{"", gmproto.MediaFormats_AUDIO_OGG, "audio/ogg"},
		{"application/octet-stream", gmproto.MediaFormats_AUDIO_AMR, "audio/amr"},
		{"", gmproto.MediaFormats_AUDIO_UNSPECIFIED, "audio/x-unknown"},
		{"", gmproto.MediaFormats_IMAGE_JPEG, "image/jpeg"},
		{"", 0, ""},
	} {
		got := mediaMIME(&gmproto.MediaContent{MimeType: c.sent, Format: c.format})
		if got != c.want {
			t.Errorf("mediaMIME(%q, %v) = %q, want %q", c.sent, c.format, got, c.want)
		}
	}
}

func TestConvertSettings(t *testing.T) {
	s := convertSettings(&gmproto.Settings{RCSSettings: &gmproto.RCSSettings{
		IsEnabled: true, SendReadReceipts: true, ShowTypingIndicators: false,
	}})
	if !s.HasRCS || !s.RCSEnabled || !s.SendReadReceipts || s.ShowTypingIndicators {
		t.Fatalf("rcs settings: %+v", s)
	}
	// A settings message without the RCS part says nothing about them.
	if s := convertSettings(&gmproto.Settings{}); s.HasRCS {
		t.Fatalf("no RCS part: %+v", s)
	}
}

func TestIsReauthError(t *testing.T) {
	status := func(code int) error {
		return events.HTTPError{Action: "polling", Resp: &http.Response{StatusCode: code}}
	}
	for _, c := range []struct {
		name string
		err  error
		want bool
	}{
		{"unpaired", events.ErrRequestedEntityNotFound, true},
		{"signed out", events.ErrInvalidCredentials, true},
		{"signed out, wrapped", fmt.Errorf("refresh: %w", events.ErrInvalidCredentials), true},
		{"no cookies", libgm.ErrNoCookies, true},
		{"401", status(401), true},
		{"403", status(403), true},
		// As libgm raises them, through ListenFatalError.
		{"phone's data keeps failing to decrypt", fmt.Errorf("%w: 10 data events in a row failed to decrypt", libgm.ErrPairingKeysRejected), true},
		{"phone keeps refusing requests", fmt.Errorf("%w: %w", libgm.ErrPairingPermissionDenied, status(403)), true},
		// Worth retrying: the session itself is fine.
		{"500", status(500), false},
		{"network", errors.New("dial tcp: i/o timeout"), false},
	} {
		if got := isReauthError(c.err); got != c.want {
			t.Errorf("%s: isReauthError = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestArchiveRequest(t *testing.T) {
	// As messages.google.com sends it: action 4 archives, 3 unarchives, and
	// there is no conversation data (a status there is ignored by the phone).
	for archived, action := range map[bool]int32{true: 4, false: 3} {
		req := archiveRequest("42", archived)
		if int32(req.GetAction()) != action || req.GetConversationID() != "42" || req.GetData() != nil {
			t.Errorf("archived=%v: %v", archived, req)
		}
	}
}
