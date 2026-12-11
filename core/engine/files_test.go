package engine

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"kmessage/core/api"
	"kmessage/core/gm"
)

// The media folder's naming is the previous version's: these are the names
// it produced, so files it downloaded are found again.
func TestMediaFileNamesMatchThePreviousVersion(t *testing.T) {
	for _, c := range []struct{ id, mime, want string }{
		{"abc-123_X", "image/jpeg", "abc-123_X.jpeg"},
		{"a/b+c=", "image/png", "a_b_c_.png"},
		{"v1", "video/mp4", "v1.mp4"},
		{"v2", "video/quicktime", "v2.quicktime"},
		{"a1", "audio/mp4", "a1.m4a"}, // audio is named for what it is
		{"a2", "audio/amr", "a2.amr"},
		{"a3", "audio/x-unknown", "a3.xunknown"},
		{"d1", "application/pdf", "d1.pdf"},
		{"d2", "application/vnd.ms-excel", "d2.vndmsexcel"},
		{"d3", "text/plain; charset=utf-8", "d3.plain"},
		{"d4", "", "d4.bin"},
		{"d5", "application/X-Upper", "d5.pper"},
	} {
		if got := filepath.Base(mediaPath("/data", c.id, c.mime)); got != c.want {
			t.Errorf("%s %q: got %s, want %s", c.id, c.mime, got, c.want)
		}
	}
	if got := mediaPath("/data", "x", "image/gif"); got != filepath.Join("/data", "media", "x.gif") {
		t.Fatal(got)
	}
}

func picture(id, convID string, full bool) gm.Message {
	a := gm.Media{Name: "IMG.jpg", MimeType: "image/jpeg", ThumbnailID: "thumb-" + id, ThumbnailKey: []byte("tk"), ActionMessageID: "act-" + id}
	if full {
		a.ID, a.Key = "media-"+id, []byte("k")
	}
	return gm.Message{ID: id, ConversationID: convID, SenderID: "p-" + convID, Timestamp: time.Now(), Media: []gm.Media{a}}
}

func TestDownloadingAnAttachment(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)), func(r *rig) {
			r.phone.AddMessages(picture("m1", "c", true))
			r.phone.Files["media-m1"] = []byte("JPEGDATA")
			r.phone.Files["thumb-m1"] = []byte("tiny")
		})
		r.show("c", true)
		a := r.window(api.ThreadWindowParams{ConvID: "c"}).Messages[0].Attachments[0]
		if !a.HasFull || !a.HasThumbnail || a.LocalPath != "" {
			t.Fatalf("%+v", a)
		}
		res, err := r.e.mediaFile(bg, api.MediaParams{MessageID: "m1"})
		ok(t, err)
		eq(t, "saved as", res.Path, filepath.Join(r.dir, "media", "media-m1.jpeg"))
		data, _ := os.ReadFile(res.Path)
		eq(t, "content", string(data), "JPEGDATA")
		// Once: asking again doesn't download again, and the bubble knows the file.
		_, err = r.e.mediaFile(bg, api.MediaParams{MessageID: "m1"})
		ok(t, err)
		eq(t, "downloads", len(r.phone.Calls("DownloadMedia")), 1)
		eq(t, "the bubble's file", r.window(api.ThreadWindowParams{ConvID: "c"}).Messages[0].Attachments[0].LocalPath, res.Path)
		// The preview picture is its own file.
		thumb, err := r.e.mediaFile(bg, api.MediaParams{MessageID: "m1", Thumbnail: true})
		ok(t, err)
		eq(t, "preview saved as", filepath.Base(thumb.Path), "thumb-m1.jpeg")
		// A failed download can be tried again.
		r.phone.AddMessages(picture("m2", "c", true))
		ok(t, r.e.fetchLatest("c", latestCount, false))
		if _, err := r.e.mediaFile(bg, api.MediaParams{MessageID: "m2"}); api.CodeOf(err) != api.ErrRefused {
			t.Fatalf("a file the phone doesn't have: %v", err)
		}
		r.phone.Files["media-m2"] = []byte("now it is there")
		res, err = r.e.mediaFile(bg, api.MediaParams{MessageID: "m2"})
		ok(t, err)
		if !exists(res.Path) {
			t.Fatal("not downloaded on the second try")
		}
		if _, err := r.e.mediaFile(bg, api.MediaParams{MessageID: "m1", Index: 3}); api.CodeOf(err) != api.ErrNotFound {
			t.Fatalf("no such attachment: %v", err)
		}
	})
}

// From full_media_test.dart.
func TestFullSizeRequestsGoOutOncePerPictureOnlyWhileConnected(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)), func(r *rig) {
			r.phone.AddMessages(picture("old1", "c", false), picture("old2", "c", false), picture("new", "c", true))
		})
		r.show("c", true)
		ask := func(id string, retry bool) {
			_, err := r.e.requestFullMedia(bg, api.MediaParams{MessageID: id, Retry: retry})
			ok(t, err)
		}
		// A picture the phone only sent a preview of has no file to download yet.
		res, err := r.e.mediaFile(bg, api.MediaParams{MessageID: "old1"})
		ok(t, err)
		eq(t, "path before the phone uploaded it", res.Path, "")
		ask("old1", false)
		ask("old1", false) // drawn again
		ask("old2", false)
		ask("new", false) // already has its file
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "requests", fmt.Sprint(r.phone.Calls("RequestFullMedia")), "[RequestFullMedia[old1 act-old1] RequestFullMedia[old2 act-old2]]")
		ask("old1", true) // the user tapped a picture that never loaded
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "requests after a retry", len(r.phone.Calls("RequestFullMedia")), 3)
		// Not while disconnected; asked again later.
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		r.phone.AddMessages(picture("old3", "c", false))
		r.phone.SetState(gm.StateConnected, "")
		synctest.Wait()
		ok(t, r.e.fetchLatest("c", latestCount, false))
		r.phone.SetState(gm.StateDisconnected, "")
		synctest.Wait()
		ask("old3", false)
		time.Sleep(time.Second)
		synctest.Wait()
		eq(t, "requests while offline", len(r.phone.Calls("RequestFullMedia")), 3)

		// The phone's answer is a change to the old message: its file is
		// now there, and nobody is notified about a picture from long ago.
		r.phone.SetState(gm.StateConnected, "")
		time.Sleep(10 * time.Minute)
		r.drain()
		full := picture("old1", "c", true)
		full.Timestamp = time.Now().Add(-11 * time.Minute)
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: &full})
		synctest.Wait()
		eq(t, "announced", r.notifiedOnly(), "")
		// And a later preview-only copy never takes the file away again.
		r.phone.Push(gm.Event{Kind: gm.EvMessage, Message: ptrTo(picture("old1", "c", false))})
		synctest.Wait()
		for _, m := range r.window(api.ThreadWindowParams{ConvID: "c"}).Messages {
			if m.ID == "old1" && !m.Attachments[0].HasFull {
				t.Fatal("a preview-only copy replaced the full picture")
			}
		}
	})
}

// ---- drafts ----

func TestAttachingFilesToADraft(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5)))
		r.drain()
		good, empty := tmpFile(t, "photo.jpg", "jpeg"), tmpFile(t, "empty.txt", "")
		dr, err := r.e.addDraftFiles(bg, api.DraftFilesParams{ConvID: "c", Paths: []string{good, empty, filepath.Dir(good), "/no/such/file.png", good}})
		ok(t, err)
		eq(t, "attached", strings.Join(dr.Attachments, " "), good)
		_, effects := r.drain()
		var said []string
		for _, e := range effects {
			said = append(said, e.Text)
		}
		eq(t, "what was left out, and why", strings.Join(said, " | "), "empty.txt is empty. | Folders can’t be attached. | Couldn’t read file.png.")
		eq(t, "the chat row", r.chatOf("c").DraftPreview, "1 attachment")

		// Pasted content becomes a file of its own, named for what it is.
		png := append([]byte{0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a}, make([]byte, 32)...)
		dr, err = r.e.addDraftBytes(bg, api.DraftBytesParams{ConvID: "c", Base64: base64.StdEncoding.EncodeToString(png)})
		ok(t, err)
		eq(t, "attachments", len(dr.Attachments), 2)
		pasted := dr.Attachments[1]
		if filepath.Base(pasted) != "Pasted image.png" || !strings.HasPrefix(pasted, filepath.Join(r.dir, "drafts")) {
			t.Fatalf("pasted as %s", pasted)
		}
		dr, err = r.e.addDraftBytes(bg, api.DraftBytesParams{ConvID: "c", Name: "C:\\tmp\\notes", Mime: "application/pdf", Base64: "aGk="})
		ok(t, err)
		eq(t, "name from the type", filepath.Base(dr.Attachments[2]), "notes.pdf")
		if _, err := r.e.addDraftBytes(bg, api.DraftBytesParams{ConvID: "c"}); api.CodeOf(err) != api.ErrInvalid {
			t.Fatalf("empty content: %v", err)
		}
		eq(t, "the chat row", r.chatOf("c").DraftPreview, "3 attachments")

		// Removing: a pasted file is deleted, a picked file is left alone.
		dr, err = r.e.removeDraftFiles(bg, api.DraftFilesParams{ConvID: "c", Paths: []string{pasted, good}})
		ok(t, err)
		eq(t, "left", len(dr.Attachments), 1)
		if exists(pasted) || !exists(good) {
			t.Fatalf("pasted exists: %v, picked exists: %v", exists(pasted), exists(good))
		}
	})
}

// Startup: what earlier runs left in the drafts folder goes, except files
// a draft or an unsent message still needs.
func TestDraftFilesAreCleanedAtStartupUnlessStillNeeded(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5), chat("d", 6)))
		paste := func(convID, name string) string {
			dr, err := r.e.addDraftBytes(bg, api.DraftBytesParams{ConvID: convID, Name: name, Base64: "aGVsbG8="})
			ok(t, err)
			return dr.Attachments[len(dr.Attachments)-1]
		}
		inDraft := paste("c", "kept-in-a-draft.txt")
		failed := paste("d", "kept-for-try-again.txt")
		r.phone.FailNext("SendFile", errors.New("no"))
		_, err := r.e.sendDraft(bg, api.SendDraftParams{ConvID: "d"})
		ok(t, err)
		synctest.Wait()
		voice, err := r.e.newVoicePath(bg, api.ConvParams{ConvID: "c"})
		ok(t, err)
		eq(t, "voice file name", filepath.Base(voice.Path), "Voice message.m4a")
		ok(t, os.WriteFile(voice.Path, []byte("cancelled recording"), 0o600))
		r.restart(false)
		if !exists(inDraft) || !exists(failed) {
			t.Fatal("a file still needed was deleted")
		}
		if exists(voice.Path) || exists(filepath.Dir(voice.Path)) {
			t.Fatal("a leftover file wasn't cleaned up")
		}
		dr, _ := r.e.draft(bg, api.ConvParams{ConvID: "c"})
		eq(t, "draft after a restart", strings.Join(dr.Attachments, " "), inDraft)
	})
}

// From forward_test.dart.
func TestForwarding(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		r := start(t, true, with(chat("c", 5), chat("to", 6)), func(r *rig) {
			r.phone.AddMessages(gm.Message{ID: "v1", ConversationID: "c", Timestamp: time.Now(), Text: "listen",
				Media: []gm.Media{{ID: "clip", Key: []byte("k"), Name: "Voice message", MimeType: "audio/mp4"}}})
			r.phone.AddMessages(gm.Message{ID: "v2", ConversationID: "c", Timestamp: time.Now().Add(-time.Minute),
				Media: []gm.Media{{ID: "gone", Key: []byte("k"), Name: "x.jpg", MimeType: "image/jpeg"}}})
			r.phone.Files["clip"] = []byte("audio")
		})
		r.show("c", true)
		_, err := r.e.setDraft(bg, api.SetDraftParams{ConvID: "to", Text: "my note"})
		ok(t, err)
		dr, err := r.e.forward(bg, api.ForwardParams{MessageID: "v1", ToConvID: "to"})
		ok(t, err)
		// A forwarded voice clip keeps its name and stays audio.
		eq(t, "file", filepath.Base(dr.Attachments[0]), "Voice message.m4a")
		eq(t, "its type", gm.MIMEOf(dr.Attachments[0]), "audio/mp4")
		// Text put into a chat is added after its draft, not over it.
		eq(t, "text", dr.Text, "my note\nlisten")
		// A file that can't be fetched isn't forwarded.
		if _, err := r.e.forward(bg, api.ForwardParams{MessageID: "v2", ToConvID: "to"}); api.CodeOf(err) != api.ErrRefused {
			t.Fatalf("got %v", err)
		}
		dr, _ = r.e.draft(bg, api.ConvParams{ConvID: "to"})
		eq(t, "attachments after the refusal", len(dr.Attachments), 1)
	})
}
