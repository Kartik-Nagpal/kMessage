// Package main builds libkcore, the C ABI the Flutter app loads via dart:ffi.
//
// The ABI is four functions that exchange JSON:
//
//	char* kcore_init(char* dataDir, char* logLevel)  -> {"ok":true,"result":{"hasSession":bool,"dataDir":string,"fake":bool}}
//	char* kcore_call(char* requestJSON)              -> api.Response
//	char* kcore_next_event(int timeoutMs)            -> api.Event, or NULL on timeout
//	void  kcore_free(char*)
//
// Requests look like {"method":"chatList","params":{...}}. What can be
// called, and every type involved, is declared in package api; the Dart side
// is generated from it. A call never blocks for long: slow ones answer
// {"pending": id} and finish as an event (see api.Server).
//
// Everything behind the calls is package engine. This file only starts it.
//
// Build: core/build.sh lib libkcore.so
// With KCORE_TAGS=kcoretest the library has a fake phone inside instead of
// a connection to Google Messages (see phone_fake.go).
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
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
	"kmessage/core/gm"
)

var (
	mu       sync.Mutex
	phone    gm.Client
	server   = api.NewServer()
	queue    = api.NewQueue()
	bgCtx    context.Context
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

//export kcore_init
func kcore_init(cDataDir, cLevel *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()
	if phone != nil {
		return cjson(response{OK: true, Result: map[string]any{"hasSession": phone.HasSession(), "dataDir": dataPath, "fake": fakePhone}})
	}
	dataDir := C.GoString(cDataDir)
	if dataDir == "" {
		dataDir = gm.DefaultDataDir()
	}
	dataDir = dataDirFor(dataDir)
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return cjson(response{Error: err.Error()})
	}
	lvl, err := zerolog.ParseLevel(C.GoString(cLevel))
	if err != nil || C.GoString(cLevel) == "" {
		lvl = zerolog.InfoLevel
	}
	// Over 10 MB (a few weeks of debug logging): keep the last 2 MB.
	_ = gm.TrimLog(filepath.Join(dataDir, "kcore.log"), 10<<20, 2<<20)
	logFile, err := os.OpenFile(filepath.Join(dataDir, "kcore.log"), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return cjson(response{Error: err.Error()})
	}
	log := zerolog.New(logFile).Level(lvl).With().Timestamp().Logger()
	dataPath = dataDir
	phone = newPhone(dataDir, log)
	bgCtx = context.Background()
	server.Base = bgCtx
	server.Emit = queue.Push
	eng = engine.New(engine.Options{
		Dir: dataDir, Phone: phone, Queue: queue, Log: log.With().Str("component", "engine").Logger(),
		Desktop: runtime.GOOS != "android",
	})
	api.Handle(server, "selfCheck", func(context.Context, api.None) (api.BuildInfo, error) {
		v, err := db.SelfCheck(dataPath)
		if err != nil {
			return api.BuildInfo{}, err
		}
		return api.BuildInfo{SQLite: v, Go: runtime.Version(), OS: runtime.GOOS, Arch: runtime.GOARCH}, nil
	})
	eng.Register(server)
	return cjson(response{OK: true, Result: map[string]any{"hasSession": phone.HasSession(), "dataDir": dataDir, "fake": fakePhone}})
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

//export kcore_call
func kcore_call(cReq *C.char) (out *C.char) {
	defer func() {
		if r := recover(); r != nil {
			out = cjson(api.Response{Code: api.ErrInternal, Error: fmt.Sprintf("panic: %v", r)})
		}
	}()
	if phone == nil {
		return cjson(api.Response{Code: api.ErrNotOpen, Error: "kcore_init not called"})
	}
	var req struct {
		Method string          `json:"method"`
		Params json.RawMessage `json:"params"`
	}
	if err := json.Unmarshal([]byte(C.GoString(cReq)), &req); err != nil {
		return cjson(api.Response{Code: api.ErrInvalid, Error: "bad request: " + err.Error()})
	}
	if res, handled := control(req.Method, req.Params); handled {
		return cjson(res)
	}
	return cjson(server.Call(bgCtx, req.Method, req.Params))
}
