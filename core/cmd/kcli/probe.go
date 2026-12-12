// Protocol-survey commands: raw views of what the phone sends, a listener
// that shows traffic libgm normally hides, and a guarded way to send one
// conversation action. See docs/protocol-notes.md.
//
// They talk to libgm directly (not through kcore), with the same session.
package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/exhttp"
	"google.golang.org/protobuf/proto"

	"go.mau.fi/mautrix-gmessages/pkg/libgm"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/events"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	kcore "kmessage/core/gm"
	"kmessage/core/gmraw"
)

// rawSession is a libgm client on the saved session, for the survey commands.
type rawSession struct {
	cli   *libgm.Client
	core  *kcore.Core
	ready chan struct{}
	once  sync.Once
	// onEvent, if set, sees every libgm event.
	onEvent func(any)
}

// openRaw connects and waits until the session is active (the BROWSER_ACTIVE
// alert that follows libgm's own SetActiveSession). logOut, if not nil,
// receives libgm's log as JSON lines at trace level.
func openRaw(ctx context.Context, core *kcore.Core, logOut io.Writer, onEvent func(any)) (*rawSession, error) {
	ad, err := core.Store.Load()
	if err != nil {
		return nil, err
	}
	log := zerolog.Nop()
	if logOut != nil {
		log = zerolog.New(logOut).Level(zerolog.TraceLevel).With().Timestamp().Logger()
	}
	s := &rawSession{core: core, ready: make(chan struct{}), onEvent: onEvent}
	s.cli = libgm.NewClient(ad, nil, log, exhttp.SensibleClientSettings)
	s.cli.SetEventHandler(s.handle)
	if err := s.cli.Connect(ctx); err != nil {
		return nil, fmt.Errorf("connect: %w", err)
	}
	select {
	case <-s.ready:
	case <-time.After(45 * time.Second):
		s.close()
		return nil, errors.New("timed out waiting for the session to become active")
	case <-ctx.Done():
		s.close()
		return nil, ctx.Err()
	}
	return s, nil
}

func (s *rawSession) handle(evt any) {
	switch e := evt.(type) {
	case *gmproto.UserAlertEvent:
		if e.GetAlertType() == gmproto.AlertType_BROWSER_ACTIVE {
			s.once.Do(func() { close(s.ready) })
		}
	case *events.HackySetActiveMayFail:
		go func() { _ = s.cli.SetActiveSession(context.Background()) }()
	case *events.AuthTokenRefreshed:
		go s.save()
	}
	if s.onEvent != nil {
		s.onEvent(evt)
	}
}

func (s *rawSession) save() {
	if err := s.core.Store.Save(s.cli.AuthData); err != nil {
		fmt.Fprintln(os.Stderr, "warning: session not saved:", err)
	}
}

func (s *rawSession) close() {
	s.cli.Disconnect()
	s.save()
}

func cmdRaw(ctx context.Context, core *kcore.Core, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: kcli raw conv <convID> [-show] | raw list [-folder inbox|archive|spam] [-n 25] [-show]")
	}
	sub, args := args[0], args[1:]
	fs := flag.NewFlagSet("raw "+sub, flag.ExitOnError)
	show := fs.Bool("show", false, "print names, numbers and text (default: lengths only)")
	folder := fs.String("folder", "inbox", "inbox, archive or spam (list)")
	count := fs.Int("n", 25, "how many conversations (list)")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	s, err := openRaw(ctx, core, nil, nil)
	if err != nil {
		return err
	}
	defer s.close()
	opts := gmraw.Options{Redact: !*show}
	switch sub {
	case "conv":
		if len(pos) != 1 {
			return errors.New("usage: kcli raw conv <convID>")
		}
		conv, err := s.cli.GetConversation(ctx, pos[0])
		if err != nil {
			return err
		}
		printRawMessage(conv, opts)
	case "list":
		f := gmproto.ListConversationsRequest_INBOX
		switch *folder {
		case "archive":
			f = gmproto.ListConversationsRequest_ARCHIVE
		case "spam":
			f = gmproto.ListConversationsRequest_SPAM_BLOCKED
		}
		resp, err := s.cli.ListConversations(ctx, &gmproto.ListConversationsRequest{Count: int64(*count), Folder: f})
		if err != nil {
			return err
		}
		for i, c := range resp.GetConversations() {
			name := fmt.Sprintf("<%d chars>", len([]rune(c.GetName())))
			if *show {
				name = fmt.Sprintf("%q", c.GetName())
			}
			fmt.Printf("%3d id=%s status=%s group=%v rcs=%v unread=%v pinned=%v readOnly=%v name=%s", i, c.GetConversationID(),
				c.GetStatus(), c.GetIsGroupChat(), c.GetType() == gmproto.ConversationType_RCS, c.GetUnread(), c.GetPinned(), c.GetReadOnly(), name)
			for _, u := range gmraw.UnknownFields(c, opts) {
				if !strings.Contains(u.Path, ".") { // top-level unknowns only, in the one-line view
					fmt.Printf(" ?%s=%s", u.Path, u.Value)
				}
			}
			fmt.Println()
		}
		if u := resp.ProtoReflect().GetUnknown(); len(u) > 0 {
			fmt.Println("response-level unknown fields:")
			fmt.Print(gmraw.Dump(u, opts))
		}
	default:
		return fmt.Errorf("unknown raw command %q", sub)
	}
	return nil
}

// printRawMessage prints every field as received; " ? " marks the ones
// libgm's definition of the message doesn't declare.
func printRawMessage(msg proto.Message, o gmraw.Options) {
	b, err := proto.Marshal(msg) // unknown fields are kept and re-emitted
	if err != nil {
		fmt.Println("marshal:", err)
		return
	}
	unknown := map[string]bool{}
	for _, u := range gmraw.UnknownFields(msg, o) {
		unknown[u.Path] = true
	}
	for _, f := range gmraw.Fields(b, o) {
		mark := "   "
		if unknown[f.Path] {
			mark = " ? "
		}
		fmt.Printf("%s%s\n", mark, f)
	}
}

// sniffWriter reads libgm's JSON log lines and prints the decrypted traffic
// in them: pushed events, and replies to requests this client didn't send
// (another web client's), which libgm otherwise drops.
type sniffWriter struct {
	mu   sync.Mutex
	buf  []byte
	ad   *libgm.AuthData
	opts gmraw.Options
	all  bool
}

func (w *sniffWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.buf = append(w.buf, p...)
	for {
		i := strings.IndexByte(string(w.buf), '\n')
		if i < 0 {
			break
		}
		w.line(w.buf[:i])
		w.buf = w.buf[i+1:]
	}
	return len(p), nil
}

func (w *sniffWriter) line(b []byte) {
	var l struct {
		Message   string `json:"message"`
		Data      string `json:"data"`
		EvtData   string `json:"evt_data"`
		ProtoName string `json:"proto_name"`
		IsOld     bool   `json:"is_old"`
		Action    string `json:"message_action"`
		RequestID string `json:"request_id"`
		ReqMsgID  string `json:"request_message_id"`
	}
	if json.Unmarshal(b, &l) != nil {
		return
	}
	now := time.Now().Format("15:04:05.000")
	switch l.Message {
	case "Got event":
		raw, err := base64.StdEncoding.DecodeString(l.Data)
		if err != nil {
			return
		}
		old := ""
		if l.IsOld {
			old = " (replayed)"
		}
		fmt.Printf("%s <- push %s%s\n", now, strings.TrimPrefix(l.ProtoName, "events."), old)
		w.dump(raw, &gmproto.UpdateEvents{})
	case "Unexpected response data":
		raw, err := base64.StdEncoding.DecodeString(l.EvtData)
		if err != nil {
			return
		}
		d, err := gmraw.DecodeRPCMessageData(raw, "", "", w.ad.RequestCrypto)
		if d == nil {
			fmt.Printf("%s <- reply to another client, undecodable: %v\n", now, err)
			return
		}
		fmt.Printf("%s <- reply to ANOTHER client's request: %s\n", now, d.Header())
		if err != nil {
			fmt.Printf("    ! %v\n", err)
			return
		}
		w.dump(d.Payload, gmraw.ResponseType(d.Action))
	case "Received response":
		if !w.all {
			return
		}
		raw, err := base64.StdEncoding.DecodeString(l.Data)
		if err != nil || l.Data == "" {
			return
		}
		fmt.Printf("%s <- reply to our %s\n", now, l.Action)
		w.dump(raw, nil)
	}
}

func (w *sniffWriter) dump(payload []byte, typ proto.Message) {
	unknown := map[string]bool{}
	if typ != nil {
		msg := typ.ProtoReflect().New().Interface()
		if proto.Unmarshal(payload, msg) == nil {
			for _, u := range gmraw.UnknownFields(msg, w.opts) {
				unknown[u.Path] = true
			}
		}
	}
	for _, f := range gmraw.Fields(payload, w.opts) {
		mark := "   "
		if unknown[f.Path] {
			mark = " ? "
		}
		fmt.Printf("   %s%s\n", mark, f)
	}
}

func cmdSniff(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("sniff", flag.ExitOnError)
	show := fs.Bool("show", false, "print names, numbers and text (default: lengths only)")
	all := fs.Bool("all", false, "also print replies to this client's own requests")
	logPath := fs.String("log", "", "also append libgm's full trace log to this file (holds message content)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	ad, err := core.Store.Load()
	if err != nil {
		return err
	}
	w := &sniffWriter{ad: ad, opts: gmraw.Options{Redact: !*show}, all: *all}
	var out io.Writer = w
	if *logPath != "" {
		f, err := os.OpenFile(*logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			return err
		}
		defer f.Close()
		out = io.MultiWriter(w, f)
	}
	s, err := openRaw(ctx, core, out, func(evt any) {
		now := time.Now().Format("15:04:05.000")
		switch e := evt.(type) {
		case *gmproto.UserAlertEvent:
			fmt.Printf("%s ** alert %s (%d)\n", now, e.GetAlertType(), int32(e.GetAlertType()))
		case *events.ListenTemporaryError, *events.ListenFatalError, *events.ListenRecovered,
			*events.PhoneNotResponding, *events.PhoneRespondingAgain, *events.PingFailed,
			*events.NoDataReceived, *events.GaiaLoggedOut:
			fmt.Printf("%s ** %T\n", now, e)
		}
	})
	if err != nil {
		return err
	}
	defer s.close()
	// The session in memory may have refreshed keys; decode with the live ones.
	w.mu.Lock()
	w.ad = s.cli.AuthData
	w.mu.Unlock()
	fmt.Println("listening; this client took the active session when it connected. Ctrl-C to stop.")
	<-ctx.Done()
	return nil
}

// Conversation actions the survey has identified and that are safe to try
// on a test chat: each has an inverse in this list.
var probeActions = map[int32]string{
	3:  "unarchive",
	4:  "archive",
	5:  "mute or unmute (web client: mute toggle on)",
	6:  "mute or unmute (web client: mute toggle off)",
	14: "mark as unread",
}

func testChatPath(dataDir string) string { return filepath.Join(dataDir, "test-chat") }

func cmdProbe(ctx context.Context, core *kcore.Core, dataDir string, args []string) error {
	usage := errors.New("usage: kcli probe set-test-chat <convID> | probe update -action N [-show] | probe read")
	if len(args) == 0 {
		return usage
	}
	sub, args := args[0], args[1:]
	switch sub {
	case "set-test-chat":
		if len(args) != 1 {
			return usage
		}
		fmt.Printf("Conversation %s will be the only one `kcli probe` changes. It should be archived and no-reply. Type yes to confirm: ", args[0])
		ans, _ := bufio.NewReader(os.Stdin).ReadString('\n')
		if strings.TrimSpace(ans) != "yes" {
			return errors.New("not confirmed")
		}
		return os.WriteFile(testChatPath(dataDir), []byte(args[0]+"\n"), 0o600)
	case "read":
		// Marks the test chat read (the newest message), to undo action 14.
		raw, err := os.ReadFile(testChatPath(dataDir))
		if err != nil {
			return errors.New("no test chat set: run `kcli probe set-test-chat <convID>` first")
		}
		convID := strings.TrimSpace(string(raw))
		s, err := openRaw(ctx, core, nil, nil)
		if err != nil {
			return err
		}
		defer s.close()
		before, err := s.cli.GetConversation(ctx, convID)
		if err != nil {
			return err
		}
		bb, _ := proto.Marshal(before)
		if err := s.cli.MarkRead(ctx, convID, before.GetLatestMessageID()); err != nil {
			return err
		}
		time.Sleep(1500 * time.Millisecond)
		after, err := s.cli.GetConversation(ctx, convID)
		if err != nil {
			return err
		}
		ab, _ := proto.Marshal(after)
		o := gmraw.Options{Redact: true}
		fmt.Println("after MESSAGE_READ:")
		fmt.Print(indent(strings.Join(gmraw.Diff(gmraw.Fields(bb, o), gmraw.Fields(ab, o)), "\n") + "\n"))
		return nil
	case "update":
	default:
		return usage
	}
	fs := flag.NewFlagSet("probe update", flag.ExitOnError)
	action := fs.Int("action", 0, "conversation action number")
	show := fs.Bool("show", false, "print names, numbers and text (default: lengths only)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	what, ok := probeActions[int32(*action)]
	if !ok {
		return fmt.Errorf("action %d is not on the list of identified, reversible actions; unidentified numbers are never sent", *action)
	}
	raw, err := os.ReadFile(testChatPath(dataDir))
	if err != nil {
		return errors.New("no test chat set: run `kcli probe set-test-chat <convID>` first")
	}
	convID := strings.TrimSpace(string(raw))
	s, err := openRaw(ctx, core, nil, nil)
	if err != nil {
		return err
	}
	defer s.close()
	opts := gmraw.Options{Redact: !*show}

	before, err := s.cli.GetConversation(ctx, convID)
	if err != nil {
		return fmt.Errorf("read test chat: %w", err)
	}
	bb, _ := proto.Marshal(before)
	fmt.Printf("sending action %d (%s) to test chat %s\n", *action, what, convID)
	// As the web client sends these: the action and the conversation, nothing else.
	resp, err := s.cli.UpdateConversation(ctx, &gmproto.UpdateConversationRequest{
		ConversationID: convID,
		Action:         gmproto.ConversationActionStatus(*action),
	})
	if err != nil {
		return err
	}
	rb, _ := proto.Marshal(resp)
	fmt.Println("response:")
	fmt.Print(indent(gmraw.Dump(rb, opts)))
	for _, wait := range []time.Duration{300 * time.Millisecond, time.Second, 2 * time.Second} {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(wait):
		}
		after, err := s.cli.GetConversation(ctx, convID)
		if err != nil {
			return fmt.Errorf("read back: %w", err)
		}
		ab, _ := proto.Marshal(after)
		if diff := gmraw.Diff(gmraw.Fields(bb, opts), gmraw.Fields(ab, opts)); len(diff) > 0 {
			fmt.Println("conversation changed:")
			fmt.Print(indent(strings.Join(diff, "\n") + "\n"))
			return nil
		}
	}
	fmt.Println("conversation unchanged after 3.3 s (the phone answers \"success\" to anything)")
	return nil
}

func indent(s string) string {
	if s == "" {
		return "    (empty)\n"
	}
	return "    " + strings.ReplaceAll(strings.TrimRight(s, "\n"), "\n", "\n    ") + "\n"
}
