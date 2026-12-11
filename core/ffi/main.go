// Package main builds libkcore, the C ABI the Flutter app loads via dart:ffi.
//
// The ABI is four functions that exchange JSON:
//
//	char* kcore_init(char* dataDir, char* logLevel)  -> {"ok":true,"result":{"hasSession":bool,"dataDir":string}}
//	char* kcore_call(char* requestJSON)              -> api.Response
//	char* kcore_next_event(int timeoutMs)            -> api.Event, or NULL on timeout
//	void  kcore_free(char*)
//
// Requests look like {"method":"chatList","params":{...}}. What can be
// called, and every type involved, is declared in package api; the Dart side
// is generated from it. A call never blocks for long: slow ones answer
// {"pending": id} and finish as an event (see api.Server).
//
// While the rebuild is in progress, methods the engine doesn't serve yet fall
// through to the old stateless dispatch below (removed at cutover).
//
// Build: go build -buildmode=c-shared -o libkcore.so ./ffi
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"
	"unsafe"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/engine"
	kcore "kmessage/core/gm"
)

var (
	mu       sync.Mutex
	core     *kcore.Core
	server   = api.NewServer()
	queue    = api.NewQueue()
	bgCtx    context.Context
	bgCancel context.CancelFunc
	dataPath string
	eng      *engine.Engine
)

func main() {} // required for c-shared

type response struct {
	OK     bool   `json:"ok"`
	Result any    `json:"result,omitempty"`
	Error  string `json:"error,omitempty"`
}

func cjson(v any) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		b, _ = json.Marshal(response{Error: "marshal: " + err.Error()})
	}
	return C.CString(string(b))
}

// push took the old core's events to the app. Nothing reads them now: the
// engine reports changes through queue instead. Kept so the old dispatch
// below still compiles until it is deleted.
func push(any) {}

//export kcore_init
func kcore_init(cDataDir, cLevel *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()
	if core != nil {
		return cjson(response{OK: true, Result: map[string]any{"hasSession": core.HasSession()}})
	}
	dataDir := C.GoString(cDataDir)
	if dataDir == "" {
		dataDir = kcore.DefaultDataDir()
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return cjson(response{Error: err.Error()})
	}
	lvl, err := zerolog.ParseLevel(C.GoString(cLevel))
	if err != nil || C.GoString(cLevel) == "" {
		lvl = zerolog.InfoLevel
	}
	// Over 10 MB (a few weeks of debug logging): keep the last 2 MB.
	_ = kcore.TrimLog(filepath.Join(dataDir, "kcore.log"), 10<<20, 2<<20)
	logFile, err := os.OpenFile(filepath.Join(dataDir, "kcore.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return cjson(response{Error: err.Error()})
	}
	log := zerolog.New(logFile).Level(lvl).With().Timestamp().Logger()
	dataPath = dataDir
	core = kcore.New(dataDir, log)
	// Desktop: the session file is encrypted with a key in the system
	// keyring. (Nil on Android, where the app hands over a key unwrapped by
	// the Android Keystore with "sessionKey" before it connects.)
	core.Store.Keys = kcore.OSKeySource(dataDir)
	core.OnEvent(func(e kcore.Event) { push(e) })
	bgCtx, bgCancel = context.WithCancel(context.Background())
	server.Base = bgCtx
	server.Emit = queue.Push
	eng = engine.New(engine.Options{
		Dir: dataDir, Phone: core, Queue: queue, Log: log.With().Str("component", "engine").Logger(),
		Desktop: runtime.GOOS != "android",
	})
	registerHandlers()
	eng.Register(server)
	return cjson(response{OK: true, Result: map[string]any{"hasSession": core.HasSession(), "dataDir": dataDir}})
}

//export kcore_free
func kcore_free(p *C.char) { C.free(unsafe.Pointer(p)) }

//export kcore_next_event
func kcore_next_event(timeoutMs C.int) *C.char {
	e, ok := queue.Next(time.Duration(timeoutMs) * time.Millisecond)
	if !ok {
		return nil
	}
	return cjson(e)
}

// registerHandlers connects the calls declared in package api to the code
// that serves them.
func registerHandlers() {
	api.Handle(server, "selfCheck", func(context.Context, api.None) (api.BuildInfo, error) {
		v, err := db.SelfCheck(dataPath)
		if err != nil {
			return api.BuildInfo{}, err
		}
		return api.BuildInfo{SQLite: v, Go: runtime.Version(), OS: runtime.GOOS, Arch: runtime.GOARCH}, nil
	})
}

//export kcore_call
func kcore_call(cReq *C.char) (out *C.char) {
	defer func() {
		if r := recover(); r != nil {
			out = cjson(response{Error: fmt.Sprintf("panic: %v", r)})
		}
	}()
	if core == nil {
		return cjson(response{Error: "kcore_init not called"})
	}
	var req struct {
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal([]byte(C.GoString(cReq)), &req); err != nil {
		return cjson(response{Error: "bad request: " + err.Error()})
	}
	if server.Serves(req.Method) {
		return cjson(server.Call(bgCtx, req.Method, req.Params))
	}
	res, err := dispatch(req.Method, req.Params)
	if err != nil {
		return cjson(response{Error: err.Error()})
	}
	return cjson(response{OK: true, Result: res})
}

// ---- method table ----

type params struct {
	ConvID    string          `json:"convId"`
	MsgID     string          `json:"msgId"`
	Text      string          `json:"text"`
	Path      string          `json:"path"`
	Caption   string          `json:"caption"`
	Mime      string          `json:"mime"`
	Key       string          `json:"key"`
	ReplyToID string          `json:"replyToId"`
	TmpID     string          `json:"tmpId"`
	Emoji     string          `json:"emoji"`
	Remove    bool            `json:"remove"`
	Typing    bool            `json:"typing"`
	Archived  bool            `json:"archived"`
	Muted     bool            `json:"muted"`
	Folder    string          `json:"folder"`
	Count     int             `json:"count"`
	Cursor    *kcore.Cursor   `json:"cursor"`
	Cookies   json.RawMessage `json:"cookies"`
	Media     *kcore.Media    `json:"media"`
	Numbers   []string        `json:"numbers"`
	Name      string          `json:"name"`
	IDs       []string        `json:"ids"`
	URL       string          `json:"url"`
	Blocked   bool            `json:"blocked"`
	Report    bool            `json:"report"`
}

func folderOf(s string) kcore.Folder {
	switch s {
	case "archive":
		return kcore.FolderArchive
	case "spam":
		return kcore.FolderSpam
	}
	return kcore.FolderInbox
}

func callCtx(d time.Duration) (context.Context, context.CancelFunc) {
	return context.WithTimeout(bgCtx, d)
}

func dispatch(method string, raw json.RawMessage) (any, error) {
	var p params
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &p); err != nil {
			return nil, fmt.Errorf("bad params: %w", err)
		}
	}
	switch method {
	case "state":
		return map[string]any{
			"state": core.State(), "hasSession": core.HasSession(), "sessionStorage": core.Store.Storage(),
		}, nil

	case "sessionKey":
		key, err := base64.StdEncoding.DecodeString(p.Key)
		if err != nil || len(key) != 32 {
			return nil, errors.New("session key must be 32 bytes, base64")
		}
		core.Store.Keys = kcore.StaticKey(key)
		return nil, nil

	case "connect":
		// The long-poll lives on bgCtx, not a per-call timeout.
		return nil, core.Connect(bgCtx)

	case "reconnect":
		return nil, core.Reconnect(bgCtx)

	case "disconnect":
		core.Disconnect()
		return nil, nil

	case "pair":
		cookies, err := kcore.ParseCookies(p.Cookies)
		if err != nil {
			return nil, err
		}
		ctx, cancel := callCtx(5 * time.Minute)
		defer cancel()
		err = core.PairWithContexts(ctx, bgCtx, cookies, func(emoji string) {
			push(kcore.Event{Kind: kcore.EvPairEmoji, At: time.Now(), Detail: emoji})
		})
		return nil, err

	case "unpair":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.Unpair(ctx)

	case "reactivate":
		ctx, cancel := callCtx(20 * time.Second)
		defer cancel()
		return nil, core.Reactivate(ctx)

	case "listConversations":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		if p.Count == 0 {
			p.Count = 100
		}
		return core.ListConversations(ctx, folderOf(p.Folder), p.Count)

	case "listContacts":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		return core.ListContacts(ctx)

	case "listTopContacts":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return core.ListTopContacts(ctx)

	case "getOrCreateConversation":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		return core.GetOrCreateConversation(ctx, p.Numbers, p.Name)

	case "thumbnails": // {id: base64 image bytes or null}
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		return core.Thumbnails(ctx, p.IDs)

	case "groupAvatar": // base64 image bytes
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		return core.GroupAvatar(ctx, p.URL)

	case "setBlocked":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.SetBlocked(ctx, p.ConvID, p.Blocked, p.Report)

	case "renameGroup":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.RenameGroup(ctx, p.ConvID, p.Name)

	case "listConversationsPage":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		if p.Count == 0 {
			p.Count = 100
		}
		return core.ListConversationsPage(ctx, folderOf(p.Folder), p.Count, p.Cursor)

	case "fetchMessages":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		if p.Count == 0 {
			p.Count = 50
		}
		return core.FetchMessages(ctx, p.ConvID, p.Count, p.Cursor)

	case "sendText":
		ctx, cancel := callCtx(60 * time.Second)
		defer cancel()
		tmp, err := core.SendText(ctx, p.ConvID, p.Text, kcore.SendOptions{ReplyToID: p.ReplyToID, TmpID: p.TmpID})
		return map[string]string{"tmpId": tmp}, err

	case "sendFile":
		ctx, cancel := callCtx(5 * time.Minute)
		defer cancel()
		tmp, err := core.SendFile(ctx, p.ConvID, p.Path, p.Caption,
			kcore.SendOptions{ReplyToID: p.ReplyToID, TmpID: p.TmpID, MIME: p.Mime})
		return map[string]string{"tmpId": tmp}, err

	case "react":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.React(ctx, p.ConvID, p.MsgID, p.Emoji, p.Remove)

	case "markRead":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.MarkRead(ctx, p.ConvID, p.MsgID)

	case "setTyping":
		ctx, cancel := callCtx(15 * time.Second)
		defer cancel()
		return nil, core.SetTyping(ctx, p.ConvID, p.Typing)

	case "deleteMessage":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.DeleteMessage(ctx, p.MsgID)

	case "deleteConversation":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.DeleteConversation(ctx, p.ConvID)

	case "setArchived":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.SetArchived(ctx, p.ConvID, p.Archived)

	case "setMuted":
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.SetMuted(ctx, p.ConvID, p.Muted)

	case "requestFullMedia":
		// Asks the phone to upload a full-size attachment; it arrives as a message update.
		if p.Media == nil {
			return nil, fmt.Errorf("media required")
		}
		ctx, cancel := callCtx(30 * time.Second)
		defer cancel()
		return nil, core.RequestFullMedia(ctx, p.MsgID, p.Media.ActionMessageID)

	case "downloadMedia":
		// Downloads to p.Path (the app picks a cache path) and returns it.
		if p.Media == nil || p.Path == "" {
			return nil, fmt.Errorf("media and path required")
		}
		ctx, cancel := callCtx(5 * time.Minute)
		defer cancel()
		if err := os.MkdirAll(filepath.Dir(p.Path), 0o700); err != nil {
			return nil, err
		}
		tmp := p.Path + ".part"
		f, err := os.Create(tmp)
		if err != nil {
			return nil, err
		}
		err = core.DownloadMedia(ctx, *p.Media, f)
		f.Close()
		if err != nil {
			os.Remove(tmp)
			return nil, err
		}
		return map[string]string{"path": p.Path}, os.Rename(tmp, p.Path)
	}
	return nil, fmt.Errorf("unknown method %q", method)
}
