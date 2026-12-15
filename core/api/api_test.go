package api

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestChangesAreMergedAndNeverDropped(t *testing.T) {
	q := NewQueue()
	for range 10000 {
		q.MarkDirty("chats", "thread:a")
	}
	q.MarkDirty("thread:b")
	e, ok := q.Next(time.Second)
	if !ok || e.Dirty == nil {
		t.Fatalf("got %+v", e)
	}
	if want := []string{"chats", "thread:a", "thread:b"}; !reflect.DeepEqual(e.Dirty.Scopes, want) || e.Dirty.Rev != 10001 {
		t.Fatalf("got %v rev %d", e.Dirty.Scopes, e.Dirty.Rev)
	}
	if _, ok := q.Next(10 * time.Millisecond); ok {
		t.Fatal("the set should be empty after it was read")
	}
}

func TestEffectsArriveInOrderBeforeChanges(t *testing.T) {
	q := NewQueue()
	q.MarkDirty("chats")
	a := q.Effect(Effect{Type: EffectNotify})
	b := q.Effect(Effect{Type: EffectDismiss})
	if a != 1 || b != 2 || q.LastEffect() != 2 {
		t.Fatalf("seq %d %d last %d", a, b, q.LastEffect())
	}
	var got []string
	for {
		e, ok := q.Next(10 * time.Millisecond)
		if !ok {
			break
		}
		switch {
		case e.Effect != nil:
			got = append(got, string(e.Effect.Type))
		case e.Dirty != nil:
			got = append(got, "dirty")
		}
	}
	if strings.Join(got, ",") != "notify,dismiss,dirty" {
		t.Fatalf("got %v", got)
	}
}

func TestNextWakesForAnEventFromAnotherGoroutine(t *testing.T) {
	q := NewQueue()
	go func() {
		time.Sleep(20 * time.Millisecond)
		q.MarkDirty("status")
	}()
	if e, ok := q.Next(5 * time.Second); !ok || e.Dirty == nil {
		t.Fatal("did not wake")
	}
}

func TestServerCallsAndLongCalls(t *testing.T) {
	q := NewQueue()
	s := NewServer()
	s.Emit = q.Push
	Handle(s, "chatList", func(_ context.Context, p ChatListParams) (ChatList, error) {
		return ChatList{Folder: p.Folder, Rev: 7}, nil
	})
	Handle(s, "chat", func(_ context.Context, p ConvParams) (ChatResult, error) {
		return ChatResult{}, Errorf(ErrNotFound, "no chat %s", p.ConvID)
	})
	Handle(s, "selfCheck", func(context.Context, None) (BuildInfo, error) { panic("boom") })
	Handle(s, "startChat", func(_ context.Context, p StartChatParams) (ChatResult, error) {
		return ChatResult{Chat: &Chat{ID: p.Numbers[0]}}, nil
	})

	r := s.Call(context.Background(), "chatList", json.RawMessage(`{"folder":"archive"}`))
	if !r.OK || r.Result.(ChatList).Folder != FolderArchive {
		t.Fatalf("chatList: %+v", r)
	}
	if r := s.Call(context.Background(), "chat", json.RawMessage(`{"convId":"x"}`)); r.OK || r.Code != ErrNotFound || r.Error != "no chat x" {
		t.Fatalf("error: %+v", r)
	}
	if r := s.Call(context.Background(), "selfCheck", nil); r.OK || r.Code != ErrInternal {
		t.Fatalf("a panic should be an internal error: %+v", r)
	}
	if r := s.Call(context.Background(), "nope", nil); r.OK || r.Code != ErrInvalid {
		t.Fatalf("unknown method: %+v", r)
	}
	if r := s.Call(context.Background(), "chatList", json.RawMessage(`{"folder":5}`)); r.OK || r.Code != ErrInvalid {
		t.Fatalf("bad params: %+v", r)
	}

	// A long call answers "pending" at once and finishes as an event.
	r = s.Call(context.Background(), "startChat", json.RawMessage(`{"numbers":["+1555"]}`))
	if !r.OK || r.Pending == 0 || r.Result != nil {
		t.Fatalf("op: %+v", r)
	}
	e, ok := q.Next(5 * time.Second)
	if !ok || e.Op == nil || e.Op.ID != r.Pending || !e.Op.OK {
		t.Fatalf("op result: %+v", e)
	}
	var res ChatResult
	if err := json.Unmarshal(e.Op.Result, &res); err != nil || res.Chat.ID != "+1555" {
		t.Fatalf("op payload: %s %v", e.Op.Result, err)
	}
}

func TestHandleRefusesWrongTypesAndNames(t *testing.T) {
	mustPanic := func(name string, f func()) {
		t.Helper()
		defer func() {
			if recover() == nil {
				t.Errorf("%s: expected a panic", name)
			}
		}()
		f()
	}
	s := NewServer()
	mustPanic("unknown", func() { Handle(s, "nope", func(context.Context, None) (None, error) { return None{}, nil }) })
	mustPanic("types", func() { Handle(s, "chat", func(context.Context, None) (None, error) { return None{}, nil }) })
}

// What the table promises, so the generated Dart and the docs can rely on it.
func TestMethodTableIsWellFormed(t *testing.T) {
	seen := map[string]bool{}
	for _, m := range Methods {
		if seen[m.Name] {
			t.Errorf("%s is declared twice", m.Name)
		}
		seen[m.Name] = true
		if m.Doc == "" {
			t.Errorf("%s has no description", m.Name)
		}
		if m.Params.Kind() != reflect.Struct || m.Result.Kind() != reflect.Struct {
			t.Errorf("%s: params and result must be structs", m.Name)
		}
	}
	enums := map[reflect.Type]bool{}
	for _, e := range Enums {
		enums[e.Type] = true
		if len(e.Values) == 0 {
			t.Errorf("%v has no values", e.Type)
		}
	}
	// Every string-based named type used in a boundary struct must be a declared enum.
	var walk func(reflect.Type, map[reflect.Type]bool)
	walk = func(t2 reflect.Type, done map[reflect.Type]bool) {
		for t2.Kind() == reflect.Pointer || t2.Kind() == reflect.Slice {
			t2 = t2.Elem()
		}
		if t2.Kind() == reflect.String && t2.PkgPath() != "" && !enums[t2] {
			t.Errorf("%v is used across the boundary but isn't in Enums", t2)
		}
		if t2.Kind() != reflect.Struct || done[t2] || t2 == reflect.TypeFor[time.Time]() {
			return
		}
		done[t2] = true
		for i := range t2.NumField() {
			f := t2.Field(i)
			if tag := f.Tag.Get("json"); tag == "" || strings.Contains(tag, "omitempty") {
				t.Errorf("%v.%s: needs a json tag without omitempty (the app expects every field)", t2, f.Name)
			}
			walk(f.Type, done)
		}
	}
	done := map[reflect.Type]bool{}
	for _, m := range Methods {
		walk(m.Params, done)
		walk(m.Result, done)
	}
	for _, t2 := range Types {
		walk(t2, done)
	}
}
