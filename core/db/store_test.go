package db

import (
	"context"
	"fmt"
	"math/rand"
	"testing"
	"time"

	"kmessage/core/gm"
)

var (
	ctx = context.Background()
	t0  = time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
)

func msg(id, conv, text string, at int) *gm.Message {
	return &gm.Message{ID: id, ConversationID: conv, Text: text, Timestamp: t0.Add(time.Duration(at) * time.Minute), Status: gm.StatusReceived, Transport: "rcs"}
}

func ids[T any](rows []T, id func(T) string) string {
	var out []string
	for _, r := range rows {
		out = append(out, id(r))
	}
	return fmt.Sprint(out)
}

func search(t *testing.T, d *DB, q string) string {
	t.Helper()
	hits, err := d.Search(ctx, q, "", 200)
	if err != nil {
		t.Fatalf("search %q: %v", q, err)
	}
	return ids(hits, func(h Hit) string { return h.ID })
}

func TestConversationRoundTrip(t *testing.T) {
	d := open(t)
	c := &gm.Conversation{ID: "c1", Name: "Ada", IsRCS: true, Unread: true, Muted: true, Pinned: true, LastMessageAt: t0,
		LastMessageID: "m9", Preview: "hi", OutgoingID: "me", AvatarColor: "#fff",
		Participants: []gm.Participant{{ID: "p1", Name: "Ada", FullName: "Ada L", Number: "+1555", IsVisible: true}, {ID: "me", IsMe: true}}}
	if err := d.UpsertConversations(ctx, Fresh, c); err != nil {
		t.Fatal(err)
	}
	got, err := d.Conversation(ctx, "c1")
	if err != nil || got == nil {
		t.Fatal(got, err)
	}
	if fmt.Sprintf("%+v", got) != fmt.Sprintf("%+v", c) {
		t.Fatalf("\n got %+v\nwant %+v", got, c)
	}
	// A pushed update without participants keeps the list.
	if err := d.UpsertConversations(ctx, Fresh, &gm.Conversation{ID: "c1", Name: "Ada B", LastMessageAt: t0}); err != nil {
		t.Fatal(err)
	}
	got, _ = d.Conversation(ctx, "c1")
	if got.Name != "Ada B" || len(got.Participants) != 2 || got.Muted {
		t.Fatalf("%+v", got)
	}
	if none, err := d.Conversation(ctx, "nope"); none != nil || err != nil {
		t.Fatal(none, err)
	}
}

func TestMessagesPageNewestFirstAndReportChanges(t *testing.T) {
	d := open(t)
	var all []*gm.Message
	for i := range 10 {
		all = append(all, msg(fmt.Sprint("m", i), "c", fmt.Sprint("text ", i), i))
	}
	if err := d.UpsertMessages(ctx, 1, all...); err != nil {
		t.Fatal(err)
	}
	page, _ := d.Messages(ctx, "c", 0, "", 4)
	if got := ids(page, func(r Row) string { return r.ID }); got != "[m9 m8 m7 m6]" {
		t.Fatal(got)
	}
	last := page[len(page)-1]
	older, _ := d.Messages(ctx, "c", last.Timestamp.UnixMicro(), last.ID, 4)
	if got := ids(older, func(r Row) string { return r.ID }); got != "[m5 m4 m3 m2]" {
		t.Fatal(got)
	}
	// A status change bumps only that row's revision.
	m3 := *all[3]
	m3.Status = gm.StatusRead
	if err := d.UpsertMessages(ctx, 2, &m3); err != nil {
		t.Fatal(err)
	}
	changed, _ := d.MessagesChangedSince(ctx, "c", 1, 0)
	if len(changed) != 1 || changed[0].ID != "m3" || changed[0].Status != gm.StatusRead || changed[0].Rev != 2 {
		t.Fatalf("%+v", changed)
	}
	if max, _ := d.MaxRev(ctx); max != 2 {
		t.Fatal(max)
	}
}

// From search_backfill_test.dart: accents, prefixes, re-upserts and deletions.
func TestSearch(t *testing.T) {
	d := open(t)
	if err := d.UpsertConversations(ctx, Fresh, &gm.Conversation{ID: "c"}, &gm.Conversation{ID: "gone", Deleted: true}); err != nil {
		t.Fatal(err)
	}
	if err := d.UpsertMessages(ctx, 1,
		msg("m1", "c", "Meet at the café tomorrow", 1),
		msg("m2", "c", "Tomorrowland tickets", 2),
		msg("m3", "c", "nothing relevant", 3),
		msg("m4", "gone", "café in a deleted chat", 4),
		msg("m5", "other", "café elsewhere", 5),
	); err != nil {
		t.Fatal(err)
	}
	for q, want := range map[string]string{
		"cafe":          "[m5 m1]", // accent-insensitive, newest first, deleted chat left out
		"CAFÉ":          "[m5 m1]",
		"tom":           "[m2 m1]", // prefix
		"cafe tomorrow": "[m1]",    // all words
		"zzz":           "[]",
		"":              "[]",
		`"`:             "[]", // hostile input must not be a syntax error
		`a" OR b:c -d*`: "[]",
		"--":            "[]",
	} {
		if got := search(t, d, q); got != want {
			t.Errorf("search %q = %s, want %s", q, got, want)
		}
	}
	if hits, _ := d.Search(ctx, "cafe", "c", 10); len(hits) != 1 || hits[0].ID != "m1" || hits[0].Snippet != "Meet at the \x01café\x02 tomorrow" {
		t.Errorf("one chat: %+v", hits)
	}

	// Edited text: the old words stop matching, the new ones match.
	edited := msg("m1", "c", "Meet at the bakery", 1)
	if err := d.UpsertMessages(ctx, 2, edited); err != nil {
		t.Fatal(err)
	}
	if got := search(t, d, "cafe"); got != "[m5]" {
		t.Errorf("after edit: %s", got)
	}
	if got := search(t, d, "bakery"); got != "[m1]" {
		t.Errorf("after edit: %s", got)
	}
	// Deleted for me: gone from search, though the row stays.
	deleted := msg("m2", "c", "Tomorrowland tickets", 2)
	deleted.Status = gm.StatusDeleted
	if err := d.UpsertMessages(ctx, 3, deleted); err != nil {
		t.Fatal(err)
	}
	if got := search(t, d, "tomorrowland"); got != "[]" {
		t.Errorf("after delete: %s", got)
	}
	if err := d.SearchIntegrity(ctx); err != nil {
		t.Fatal(err)
	}
}

// The search index must agree with the table after any sequence of writes.
func TestSearchIndexStaysConsistent(t *testing.T) {
	d := open(t)
	r := rand.New(rand.NewSource(1))
	words := []string{"alpha", "béta", "gamma", "delta", ""}
	statuses := []gm.MessageStatus{gm.StatusReceived, gm.StatusSent, gm.StatusDeleted, gm.StatusTombstone, gm.StatusRead}
	for i := range 2000 {
		m := msg(fmt.Sprint("m", r.Intn(60)), "c", words[r.Intn(len(words))]+" "+words[r.Intn(len(words))], r.Intn(100))
		m.Status = statuses[r.Intn(len(statuses))]
		if err := d.UpsertMessages(ctx, int64(i), m); err != nil {
			t.Fatal(err)
		}
	}
	if err := d.SearchIntegrity(ctx); err != nil {
		t.Fatalf("index and table disagree: %v", err)
	}
	rows, _ := d.Messages(ctx, "c", 0, "", 1000)
	want := 0
	for _, row := range rows {
		if row.Status != gm.StatusDeleted && row.Status != gm.StatusTombstone && (row.Text == "alpha alpha" || len(row.Text) > 5 && (row.Text[:5] == "alpha" || row.Text[len(row.Text)-5:] == "alpha")) {
			want++
		}
	}
	hits, _ := d.Search(ctx, "alpha", "", 1000)
	if len(hits) != want {
		t.Fatalf("search found %d, the table says %d", len(hits), want)
	}
}

// From full_media_test.dart: a preview-only copy never replaces a full one.
func TestThumbnailNeverReplacesFullMedia(t *testing.T) {
	d := open(t)
	full := msg("m1", "c", "", 1)
	full.Media = []gm.Media{{ID: "file1", Key: []byte("k"), MimeType: "image/jpeg", ActionMessageID: "a1", ThumbnailID: "t1", ThumbnailKey: []byte("tk")}}
	if err := d.UpsertMessages(ctx, 1, full); err != nil {
		t.Fatal(err)
	}
	thumbOnly := msg("m1", "c", "", 1)
	thumbOnly.Status = gm.StatusRead
	thumbOnly.Media = []gm.Media{{MimeType: "image/jpeg", ActionMessageID: "a1"}}
	if err := d.UpsertMessages(ctx, 2, thumbOnly); err != nil {
		t.Fatal(err)
	}
	got, _ := d.Message(ctx, "m1")
	if a := got.Media[0]; a.ID != "file1" || string(a.Key) != "k" || a.ThumbnailID != "t1" || got.Status != gm.StatusRead {
		t.Fatalf("lost the full file: %+v", got.Media)
	}
	// The reverse does replace: a full copy arriving for a preview-only row.
	preview := msg("m2", "c", "", 2)
	preview.Media = []gm.Media{{MimeType: "image/jpeg", ActionMessageID: "a2"}}
	_ = d.UpsertMessages(ctx, 3, preview)
	nowFull := msg("m2", "c", "", 2)
	nowFull.Media = []gm.Media{{ID: "file2", Key: []byte("k2"), MimeType: "image/jpeg", ActionMessageID: "a2"}}
	_ = d.UpsertMessages(ctx, 4, nowFull)
	if got, _ := d.Message(ctx, "m2"); got.Media[0].ID != "file2" {
		t.Fatalf("%+v", got.Media)
	}
}

func TestEchoKeepsItsTmpID(t *testing.T) {
	d := open(t)
	sent := msg("m1", "c", "hi", 1)
	sent.TmpID, sent.FromMe = "tmp-1", true
	_ = d.UpsertMessages(ctx, 1, sent)
	// Later updates from the phone ("delivered") come without the tmpId.
	later := msg("m1", "c", "hi", 1)
	later.FromMe, later.Status = true, gm.StatusDelivered
	_ = d.UpsertMessages(ctx, 2, later)
	got, err := d.MessageByTmpID(ctx, "tmp-1")
	if err != nil || got == nil || got.Status != gm.StatusDelivered {
		t.Fatalf("%+v %v", got, err)
	}
}

func TestKV(t *testing.T) {
	d := open(t)
	if _, ok, _ := d.KV(ctx, "k"); ok {
		t.Fatal("unexpected value")
	}
	_ = d.SetKV(ctx, "k", "1")
	_ = d.SetKV(ctx, "k", "2")
	if v, ok, err := d.KV(ctx, "k"); v != "2" || !ok || err != nil {
		t.Fatal(v, ok, err)
	}
}
