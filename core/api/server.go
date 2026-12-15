package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"sync"
	"sync/atomic"
)

// Error is a failed call: a code for the app and a message for the user.
type Error struct {
	Code    ErrorCode
	Message string
}

func (e *Error) Error() string { return e.Message }

// Errorf makes an Error.
func Errorf(code ErrorCode, format string, args ...any) *Error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}

// CodeOf gives the code of an error (internal for anything that isn't an Error).
func CodeOf(err error) ErrorCode {
	var e *Error
	if errors.As(err, &e) {
		return e.Code
	}
	return ErrInternal
}

// Response is the answer to a call, as it crosses the boundary.
type Response struct {
	OK      bool      `json:"ok"`
	Result  any       `json:"result,omitempty"`
	Pending int64     `json:"pending,omitempty"`
	Code    ErrorCode `json:"code,omitempty"`
	Error   string    `json:"error,omitempty"`
}

// Event is what flows from the engine to the app. Exactly one field is set.
type Event struct {
	Dirty  *Dirty  `json:"dirty,omitempty"`
	Effect *Effect `json:"effect,omitempty"`
	Op     *OpDone `json:"op,omitempty"`
}

// Server dispatches calls by name to the handlers registered for them, and
// runs Op calls in the background.
type Server struct {
	handlers map[string]func(context.Context, json.RawMessage) (any, error)
	modes    map[string]Mode
	nextOp   atomic.Int64
	wg       sync.WaitGroup

	// Emit delivers an event to the app. Set before the first call.
	Emit func(Event)
	// Base is the context Op calls run under.
	Base context.Context
}

// NewServer makes an empty Server.
func NewServer() *Server {
	s := &Server{handlers: map[string]func(context.Context, json.RawMessage) (any, error){}, modes: map[string]Mode{}, Base: context.Background()}
	for _, m := range Methods {
		s.modes[m.Name] = m.Mode
	}
	return s
}

// Handle registers fn for the named method. It panics when the name isn't in
// Methods or fn's types aren't the declared ones, so a mismatch between the
// table and the engine can't reach a user.
func Handle[P, R any](s *Server, name string, fn func(context.Context, P) (R, error)) {
	var m *Method
	for i := range Methods {
		if Methods[i].Name == name {
			m = &Methods[i]
		}
	}
	switch {
	case m == nil:
		panic("api: no such method: " + name)
	case m.Params != reflect.TypeFor[P]() || m.Result != reflect.TypeFor[R]():
		panic(fmt.Sprintf("api: %s is declared as (%v) -> %v, handler is (%v) -> %v", name, m.Params, m.Result, reflect.TypeFor[P](), reflect.TypeFor[R]()))
	case s.handlers[name] != nil:
		panic("api: " + name + " registered twice")
	}
	s.handlers[name] = func(ctx context.Context, raw json.RawMessage) (any, error) {
		var p P
		if len(raw) > 0 && string(raw) != "null" {
			if err := json.Unmarshal(raw, &p); err != nil {
				return nil, Errorf(ErrInvalid, "bad parameters for %s: %v", name, err)
			}
		}
		return fn(ctx, p)
	}
}

// Serves reports whether a handler is registered for the method.
func (s *Server) Serves(method string) bool { return s.handlers[method] != nil }

// Missing lists declared methods that have no handler yet.
func (s *Server) Missing() []string {
	var out []string
	for _, m := range Methods {
		if s.handlers[m.Name] == nil {
			out = append(out, m.Name)
		}
	}
	return out
}

// Call runs one call. Op calls return a pending id at once and finish as an
// OpDone event.
func (s *Server) Call(ctx context.Context, method string, params json.RawMessage) Response {
	h := s.handlers[method]
	if h == nil {
		return Response{Code: ErrInvalid, Error: "unknown method: " + method}
	}
	if s.modes[method] != Op {
		return respond(safely(ctx, h, params))
	}
	id := s.nextOp.Add(1)
	s.wg.Add(1)
	go func() {
		defer s.wg.Done()
		res, err := safely(s.Base, h, params)
		done := &OpDone{ID: id, OK: err == nil}
		if err != nil {
			done.Code, done.Error = CodeOf(err), err.Error()
		} else if b, mErr := json.Marshal(res); mErr != nil {
			done.OK, done.Code, done.Error = false, ErrInternal, mErr.Error()
		} else {
			done.Result = b
		}
		if s.Emit != nil {
			s.Emit(Event{Op: done})
		}
	}()
	return Response{OK: true, Pending: id}
}

// Wait blocks until every running Op has finished.
func (s *Server) Wait() { s.wg.Wait() }

func respond(res any, err error) Response {
	if err != nil {
		return Response{Code: CodeOf(err), Error: err.Error()}
	}
	return Response{OK: true, Result: res}
}

// safely turns a panic in a handler into an error: one bad call must not
// take the app down.
func safely(ctx context.Context, h func(context.Context, json.RawMessage) (any, error), params json.RawMessage) (res any, err error) {
	defer func() {
		if p := recover(); p != nil {
			res, err = nil, Errorf(ErrInternal, "internal error: %v", p)
		}
	}()
	return h(ctx, params)
}
