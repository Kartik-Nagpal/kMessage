// kcli is the Phase 0 dev tool for kMessage: it exercises kcore (and libgm)
// against a real phone without any UI.
//
//	kcli pair --cookies cookies.json
//	kcli list [-n 25] [-folder inbox|archive|spam]
//	kcli history <convID> [-n 20]
//	kcli tail [-log soak.log]
//	kcli send <convID> <text...> [-reply <msgID>]
//	kcli sendfile <convID> <path> [-caption text]
//	kcli react <convID> <msgID> <emoji> [-remove]
//	kcli backfill [-conv <convID> | -all] [-page 50] [-delay 500ms]
//	kcli status | unpair
//	kcli raw | sniff | probe     (protocol survey, see probe.go)
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/db"
	kcore "kmessage/core/gm"
	"kmessage/core/importer"
)

var (
	dataDir  = flag.String("data", kcore.DefaultDataDir(), "data directory (session, backfill output)")
	logLevel = flag.String("loglevel", "warn", "libgm/core log level: trace|debug|info|warn|error")
	asJSON   = flag.Bool("json", false, "print raw JSON instead of human-readable output")
)

func usage() {
	fmt.Fprintf(os.Stderr, `kcli — kMessage Phase 0 dev tool

usage: kcli [global flags] <command> [args]

commands:
  pair -cookies FILE           pair via Google account (cookies exported from a private browser window)
  status                       show session info and connection state
  dbcheck                      check the SQLite built into this binary (no phone needed)
  import                       move the old app's cache.db in -data into the new database (no phone needed)
  sync [-archive] [-history] [-tail]
                               run the engine against the phone until it has caught up (reads only; see -session)
  chats [-folder F] [-show]    what the engine has stored (no phone needed)
  diff OLD_CACHE.DB            compare what the engine has stored with the old app's cache (no phone needed)
  search TEXT... [-conv ID]    search stored messages and chat names (no phone needed; text shown only with -show)
  export CONV [-out FILE]      write a conversation's stored messages to a file, one JSON object per line (no phone needed)
  list [-n N] [-folder F]      list conversations (F = inbox|archive|spam)
  history CONV [-n N]          show recent messages in a conversation
  tail [-log FILE]             connect and stream live events (use for session soak tests)
  send CONV TEXT... [-reply ID]
  sendfile CONV PATH [-caption TEXT]
  react CONV MSGID EMOJI [-remove]
  backfill [-conv ID | -all] [-page N] [-delay D]
                               page through full history; writes JSONL to <data>/backfill/
  contacts [-thumbs]           count contacts / top contacts (and photos with -thumbs); no names printed
  unpair                       remove this device from the account and delete local session

protocol survey (docs/protocol-notes.md); values print as lengths unless -show:
  raw conv CONV                every field of a conversation as the phone sends it (? = unknown to libgm)
  raw list [-folder F] [-n N]  conversations with their unknown top-level fields
  sniff [-all] [-log FILE]     pushed events, and replies to another web client's requests
  probe set-test-chat CONV     name the one conversation probe may change
  probe update -action N       send one identified conversation action to the test chat; show what changed

global flags:
`)
	flag.PrintDefaults()
}

func main() {
	flag.Usage = usage
	flag.Parse()
	if flag.NArg() < 1 {
		usage()
		os.Exit(2)
	}
	lvl, err := zerolog.ParseLevel(*logLevel)
	if err != nil {
		fatal(err)
	}
	log := zerolog.New(zerolog.ConsoleWriter{Out: os.Stderr, TimeFormat: time.TimeOnly}).
		Level(lvl).With().Timestamp().Logger()

	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	core := kcore.New(*dataDir, log)
	core.Store.Keys = kcore.OSKeySource(*dataDir) // as the app does: see SessionStore
	core.AutoReclaim = true                       // nothing else decides for a CLI; see Core.AutoReclaim
	if *sessionDir != "" {
		// A visitor on another kMessage's sign-in: read it, never write it,
		// and never take the phone's attention from the devices in use.
		core = kcore.New(*sessionDir, log)
		core.Store.Keys = kcore.OSKeySource(*sessionDir)
		core.Store.ReadOnly = true
	}
	cmd, args := flag.Arg(0), flag.Args()[1:]
	switch cmd {
	case "import":
		// No phone needed: moves the old app's cache.db in -data into the new
		// database (see package importer). Run it on a copy to try it out.
		if !importer.Needed(*dataDir) {
			fmt.Println("nothing to import: no cache.db here, or kmessage.db already exists")
			break
		}
		var rep *importer.Report
		tenth := int64(-1)
		rep, err = importer.Run(ctx, *dataDir, func(done, total int64) {
			if t := done * 10 / max(total, 1); t != tenth { // a line every 10%
				tenth = t
				fmt.Fprintf(os.Stderr, "%d / %d messages\n", done, total)
			}
		})
		if err == nil {
			out, _ := json.MarshalIndent(rep, "", "  ")
			fmt.Println(string(out))
		}
	case "dbcheck":
		// No phone needed: checks the SQLite built into this binary.
		var v string
		if err = os.MkdirAll(*dataDir, 0o700); err == nil {
			v, err = db.SelfCheck(*dataDir)
		}
		if err == nil {
			fmt.Printf("SQLite %s with full-text search: ok\n", v)
		}
	case "sync":
		err = cmdSync(ctx, log, args)
	case "chats":
		err = cmdChats(ctx, log, args)
	case "diff":
		err = cmdDiff(ctx, log, args)
	case "search":
		err = cmdSearch(ctx, log, args)
	case "export":
		err = cmdExport(ctx, log, args)
	case "pair":
		err = cmdPair(ctx, core, args)
	case "status":
		err = cmdStatus(ctx, core)
	case "list":
		err = cmdList(ctx, core, args)
	case "contacts":
		err = cmdContacts(ctx, core, args)
	case "history":
		err = cmdHistory(ctx, core, args)
	case "tail":
		err = cmdTail(ctx, core, args)
	case "send":
		err = cmdSend(ctx, core, args)
	case "sendfile":
		err = cmdSendFile(ctx, core, args)
	case "react":
		err = cmdReact(ctx, core, args)
	case "backfill":
		err = cmdBackfill(ctx, core, args)
	case "unpair":
		err = cmdUnpair(ctx, core)
	case "raw":
		err = cmdRaw(ctx, core, args)
	case "sniff":
		err = cmdSniff(ctx, core, args)
	case "probe":
		err = cmdProbe(ctx, core, *dataDir, args)
	default:
		usage()
		os.Exit(2)
	}
	core.Disconnect()
	if err != nil {
		fatal(err)
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "error:", err)
	os.Exit(1)
}

// connect loads the session, starts the long-poll and waits until active.
func connect(ctx context.Context, core *kcore.Core) error {
	if err := core.Connect(ctx); err != nil {
		return err
	}
	wctx, cancel := context.WithTimeout(ctx, 45*time.Second)
	defer cancel()
	return core.WaitConnected(wctx)
}

// parseInterleaved lets flags appear after positional args (Go's flag package
// stops at the first non-flag).
func parseInterleaved(fs *flag.FlagSet, args []string) ([]string, error) {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			return nil, err
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos, nil
		}
		pos = append(pos, args[0])
		args = args[1:]
	}
}

func printJSON(v any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	_ = enc.Encode(v)
}

// ---- commands ----

func cmdPair(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("pair", flag.ExitOnError)
	cookiePath := fs.String("cookies", "", "path to cookies JSON (object or Cookie-Editor array export)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	if *cookiePath == "" {
		return errors.New("-cookies is required")
	}
	data, err := os.ReadFile(*cookiePath)
	if err != nil {
		return err
	}
	cookies, err := kcore.ParseCookies(data)
	if err != nil {
		return err
	}
	fmt.Println("Contacting phone via Google account…")
	pctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	err = core.Pair(pctx, cookies, func(emoji string) {
		fmt.Printf("\n   On your phone, tap this emoji in Google Messages:   %s\n\n", emoji)
	})
	if err != nil {
		return err
	}
	fmt.Println("Paired. Session saved to", core.Store.Path)
	if core.Store.Storage() == "file" {
		fmt.Fprintln(os.Stderr, "Note: no system keyring was found, so the session (your Google sign-in) is a plain file only your user can read.")
	}
	fmt.Println("Waiting for session to become active…")
	wctx, wcancel := context.WithTimeout(ctx, 45*time.Second)
	defer wcancel()
	if err := core.WaitConnected(wctx); err != nil {
		return err
	}
	fmt.Println("Connected ✔  (you can delete the cookies file now)")
	return nil
}

func cmdStatus(ctx context.Context, core *kcore.Core) error {
	if !core.HasSession() {
		fmt.Println("No session. Run: kcli pair -cookies cookies.json")
		return nil
	}
	fmt.Println("Session file:", core.Store.Path)
	start := time.Now()
	if err := connect(ctx, core); err != nil {
		fmt.Println("State:", core.State())
		return err
	}
	fmt.Printf("State: %s (in %s)\n", core.State(), time.Since(start).Round(time.Millisecond))
	printMem()
	return nil
}

func folderFlag(s string) (kcore.Folder, error) {
	switch s {
	case "inbox", "":
		return kcore.FolderInbox, nil
	case "archive":
		return kcore.FolderArchive, nil
	case "spam":
		return kcore.FolderSpam, nil
	}
	return 0, fmt.Errorf("unknown folder %q", s)
}

func cmdList(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("list", flag.ExitOnError)
	n := fs.Int("n", 25, "number of conversations")
	folder := fs.String("folder", "inbox", "inbox|archive|spam")
	all := fs.Bool("all", false, "page through the whole folder (-n is the page size)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	f, err := folderFlag(*folder)
	if err != nil {
		return err
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	var convs []*kcore.Conversation
	if *all {
		var cur *kcore.Cursor
		for {
			page, err := core.ListConversationsPage(ctx, f, *n, cur)
			if err != nil {
				return err
			}
			convs = append(convs, page.Conversations...)
			fmt.Fprintf(os.Stderr, "page: %d (total %d)\n", len(page.Conversations), len(convs))
			if page.Next == nil {
				break
			}
			cur = page.Next
		}
	} else if convs, err = core.ListConversations(ctx, f, *n); err != nil {
		return err
	}
	if *asJSON {
		printJSON(convs)
		return nil
	}
	for _, c := range convs {
		flags := ""
		if c.Pinned {
			flags += "📌"
		}
		if c.Unread {
			flags += "●"
		}
		kind := "SMS"
		if c.IsRCS {
			kind = "RCS"
		}
		if c.IsGroup {
			kind += "/grp"
		}
		fmt.Printf("%-6s %-8s %-3s %-28s %s  %s\n",
			c.ID, kind, flags, trunc(c.Name, 28), c.LastMessageAt.Format("Jan 02 15:04"), trunc(oneLine(c.Preview), 50))
	}
	return nil
}

func cmdHistory(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("history", flag.ExitOnError)
	n := fs.Int("n", 20, "number of messages")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) != 1 {
		return errors.New("usage: history CONV [-n N]")
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	page, err := core.FetchMessages(ctx, pos[0], *n, nil)
	if err != nil {
		return err
	}
	if *asJSON {
		printJSON(page)
		return nil
	}
	fmt.Printf("(%d messages total in conversation)\n", page.Total)
	for i := len(page.Messages) - 1; i >= 0; i-- {
		printMessage(page.Messages[i])
	}
	return nil
}

func cmdTail(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("tail", flag.ExitOnError)
	logPath := fs.String("log", "", "also append every event as JSONL to this file (soak test)")
	memEvery := fs.Duration("mem", 10*time.Minute, "print memory usage at this interval (0 = off)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	var logFile io.Writer
	if *logPath != "" {
		f, err := os.OpenFile(*logPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			return err
		}
		defer f.Close()
		logFile = f
	}
	started := time.Now()
	core.OnEvent(func(e kcore.Event) {
		if logFile != nil {
			b, _ := json.Marshal(e)
			_, _ = logFile.Write(append(b, '\n'))
		}
		if *asJSON {
			b, _ := json.Marshal(e)
			fmt.Println(string(b))
			return
		}
		ts := e.At.Format(time.TimeOnly)
		switch e.Kind {
		case kcore.EvState:
			fmt.Printf("%s ── state: %s %s (uptime %s)\n", ts, e.State, e.Detail, time.Since(started).Round(time.Second))
		case kcore.EvMessage:
			if e.IsOld {
				return
			}
			fmt.Print(ts, " ")
			printMessage(e.Message)
		case kcore.EvTyping:
			verb := "stopped typing"
			if e.Typing.Typing {
				verb = "is typing…"
			}
			fmt.Printf("%s [%s] %s %s\n", ts, e.Typing.ConversationID, e.Typing.Number, verb)
		case kcore.EvConversation:
			if !e.IsOld {
				fmt.Printf("%s ~ conv %s %q unread=%v\n", ts, e.Conversation.ID, e.Conversation.Name, e.Conversation.Unread)
			}
		case kcore.EvSessionSaved:
			fmt.Printf("%s ── session saved (token refreshed)\n", ts)
		case kcore.EvSettings:
			fmt.Printf("%s ── settings: %d SIM(s)\n", ts, len(e.Settings.SIMs))
		case kcore.EvAlert:
			fmt.Printf("%s ── alert: %s\n", ts, e.Detail)
		}
	})
	if err := core.Connect(ctx); err != nil {
		return err
	}
	fmt.Println("Tailing events — Ctrl-C to stop.")
	var tick <-chan time.Time
	if *memEvery > 0 {
		t := time.NewTicker(*memEvery)
		defer t.Stop()
		tick = t.C
	}
	for {
		select {
		case <-ctx.Done():
			fmt.Printf("\nStopped after %s.\n", time.Since(started).Round(time.Second))
			printMem()
			return nil
		case <-tick:
			printMem()
		}
	}
}

func cmdSend(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("send", flag.ExitOnError)
	reply := fs.String("reply", "", "message ID to reply to")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) < 2 {
		return errors.New("usage: send CONV TEXT... [-reply ID]")
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	echo := waitForEcho(core)
	text := strings.Join(pos[1:], " ")
	tmp, err := core.SendText(ctx, pos[0], text, kcore.SendOptions{ReplyToID: *reply})
	if err != nil {
		return err
	}
	return echo(ctx, tmp, pos[0], text)
}

func cmdSendFile(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("sendfile", flag.ExitOnError)
	caption := fs.String("caption", "", "caption (sent as a separate text)")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) != 2 {
		return errors.New("usage: sendfile CONV PATH [-caption TEXT]")
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	echo := waitForEcho(core)
	tmp, err := core.SendFile(ctx, pos[0], pos[1], *caption, kcore.SendOptions{})
	if err != nil {
		return err
	}
	return echo(ctx, tmp, pos[0], "")
}

// waitForEcho returns a function that waits until the phone echoes the sent
// message back with a terminal status, so we can verify the round trip.
// Matching is by tmpID; as a fallback, an outgoing message in the same
// conversation with the same text that arrives after sending also counts.
func waitForEcho(core *kcore.Core) func(ctx context.Context, tmpID, convID, text string) error {
	msgs := make(chan *kcore.Message, 64)
	core.OnEvent(func(e kcore.Event) {
		if e.Kind == kcore.EvMessage {
			select {
			case msgs <- e.Message:
			default:
			}
		}
	})
	return func(ctx context.Context, tmpID, convID, text string) error {
		fmt.Println("Sent (tmp id", tmpID+"); waiting for phone echo…")
		sentAt := time.Now().Add(-5 * time.Second)
		timeout := time.After(60 * time.Second)
		matchedID := ""
		for {
			select {
			case m := <-msgs:
				byTmp := m.TmpID != "" && m.TmpID == tmpID
				byContent := m.FromMe && m.ConversationID == convID && text != "" &&
					m.Text == text && m.Timestamp.After(sentAt)
				if !(byTmp || byContent || (matchedID != "" && m.ID == matchedID)) {
					fmt.Printf("  (other event: conv %s id %s tmp %q status %s fromMe=%v)\n",
						m.ConversationID, m.ID, m.TmpID, m.RawStatus, m.FromMe)
					continue
				}
				matchedID = m.ID
				how := "tmpID"
				if !byTmp {
					how = "content (tmpID " + fmt.Sprintf("%q", m.TmpID) + " didn't match)"
				}
				fmt.Printf("  %s → status %s (%s) [matched by %s]\n", m.ID, m.Status, m.RawStatus, how)
				switch m.Status {
				case kcore.StatusSent, kcore.StatusDelivered, kcore.StatusRead:
					return nil
				case kcore.StatusFailed:
					return errors.New("phone reported send failure")
				}
			case <-timeout:
				return errors.New("no echo within 60s (message may still have sent; see 'other event' lines above)")
			case <-ctx.Done():
				return ctx.Err()
			}
		}
	}
}

func cmdReact(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("react", flag.ExitOnError)
	remove := fs.Bool("remove", false, "remove instead of add")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) != 3 {
		return errors.New("usage: react CONV MSGID EMOJI [-remove]")
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	if err := core.React(ctx, pos[0], pos[1], pos[2], *remove); err != nil {
		return err
	}
	fmt.Println("OK")
	return nil
}

type backfillState struct {
	Cursor *kcore.Cursor `json:"cursor"`
	Done   bool          `json:"done"`
	Count  int           `json:"count"`
}

func cmdBackfill(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("backfill", flag.ExitOnError)
	convID := fs.String("conv", "", "single conversation ID")
	all := fs.Bool("all", false, "every conversation in inbox + archive")
	pageSize := fs.Int("page", 50, "messages per request")
	delay := fs.Duration("delay", 500*time.Millisecond, "pause between pages")
	restart := fs.Bool("restart", false, "ignore saved cursors and start over")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	if (*convID == "") == !*all {
		return errors.New("specify exactly one of -conv ID or -all")
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	ids := []string{*convID}
	if *all {
		ids = nil
		for _, f := range []kcore.Folder{kcore.FolderInbox, kcore.FolderArchive} {
			convs, err := core.ListConversations(ctx, f, 1000)
			if err != nil {
				return err
			}
			for _, c := range convs {
				ids = append(ids, c.ID)
			}
		}
		fmt.Printf("Backfilling %d conversations\n", len(ids))
	}
	outDir := filepath.Join(*dataDir, "backfill")
	if err := os.MkdirAll(outDir, 0o700); err != nil {
		return err
	}
	var grand int
	start := time.Now()
	for i, id := range ids {
		n, err := backfillOne(ctx, core, outDir, id, *pageSize, *delay, *restart)
		grand += n
		if err != nil {
			return fmt.Errorf("conversation %s: %w", id, err)
		}
		fmt.Printf("[%d/%d] conv %s: %d messages\n", i+1, len(ids), id, n)
	}
	el := time.Since(start)
	fmt.Printf("Done: %d new messages in %s (%.1f msg/s). Output: %s\n",
		grand, el.Round(time.Second), float64(grand)/el.Seconds(), outDir)
	printMem()
	return nil
}

func backfillOne(ctx context.Context, core *kcore.Core, outDir, id string, pageSize int, delay time.Duration, restart bool) (int, error) {
	statePath := filepath.Join(outDir, id+".state.json")
	var st backfillState
	if !restart {
		if b, err := os.ReadFile(statePath); err == nil {
			_ = json.Unmarshal(b, &st)
		}
	}
	if st.Done {
		return 0, nil
	}
	flags := os.O_CREATE | os.O_WRONLY | os.O_APPEND
	if restart || st.Cursor == nil {
		flags |= os.O_TRUNC
		st = backfillState{}
	}
	out, err := os.OpenFile(filepath.Join(outDir, id+".jsonl"), flags, 0o600)
	if err != nil {
		return 0, err
	}
	defer out.Close()
	enc := json.NewEncoder(out)
	added := 0
	var oldest time.Time
	err = core.Backfill(ctx, id, kcore.BackfillOptions{PageSize: pageSize, Delay: delay, Start: st.Cursor},
		func(p *kcore.MessagePage) error {
			for _, m := range p.Messages {
				if err := enc.Encode(m); err != nil {
					return err
				}
				if oldest.IsZero() || m.Timestamp.Before(oldest) {
					oldest = m.Timestamp
				}
			}
			added += len(p.Messages)
			st.Count += len(p.Messages)
			st.Cursor = p.Next
			st.Done = p.Next == nil
			b, _ := json.Marshal(st)
			if err := os.WriteFile(statePath, b, 0o600); err != nil {
				return err
			}
			fmt.Printf("\r  conv %s: %d/%d (oldest %s)   ", id, st.Count, p.Total, oldest.Format("2006-01-02"))
			return nil
		})
	fmt.Print("\r\033[K")
	return added, err
}

func cmdUnpair(ctx context.Context, core *kcore.Core) error {
	if err := core.Connect(ctx); err != nil && !errors.Is(err, kcore.ErrNoSession) {
		fmt.Fprintln(os.Stderr, "warning: connect failed, deleting local session only:", err)
	}
	if err := core.Unpair(ctx); err != nil {
		return err
	}
	fmt.Println("Unpaired and local session deleted.")
	return nil
}

// ---- helpers ----

func printMessage(m *kcore.Message) {
	who := m.SenderName
	if m.FromMe {
		who = "me"
	} else if who == "" {
		who = m.SenderID
	}
	body := m.Text
	for _, md := range m.Media {
		body += fmt.Sprintf(" [%s %s %dB]", md.MimeType, md.Name, md.Size)
	}
	extra := ""
	if len(m.Reactions) > 0 {
		var rs []string
		for _, r := range m.Reactions {
			rs = append(rs, fmt.Sprintf("%s×%d", r.Emoji, len(r.ParticipantIDs)))
		}
		extra += " {" + strings.Join(rs, " ") + "}"
	}
	if m.ReplyToID != "" {
		extra += " ↩" + m.ReplyToID
	}
	fmt.Printf("[%s] %s %-4s %-14s %s%s  (%s, id %s)\n",
		m.ConversationID, m.Timestamp.Format("01-02 15:04"), m.Transport, trunc(who, 14),
		oneLine(body), extra, m.Status, m.ID)
}

func printMem() {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	rss := "?"
	if b, err := os.ReadFile("/proc/self/status"); err == nil {
		for _, line := range strings.Split(string(b), "\n") {
			if strings.HasPrefix(line, "VmRSS:") {
				rss = strings.TrimSpace(strings.TrimPrefix(line, "VmRSS:"))
			}
		}
	}
	fmt.Printf("Memory: RSS %s, Go heap %.1f MB, goroutines %d\n",
		rss, float64(ms.HeapAlloc)/1e6, runtime.NumGoroutine())
}

func trunc(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

func oneLine(s string) string { return strings.ReplaceAll(s, "\n", " ⏎ ") }

// cmdContacts prints counts only, so it is safe to run against a real account.
func cmdContacts(ctx context.Context, core *kcore.Core, args []string) error {
	fs := flag.NewFlagSet("contacts", flag.ExitOnError)
	thumbs := fs.Bool("thumbs", false, "also count contact photos for the first 50 participants")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	if err := connect(ctx, core); err != nil {
		return err
	}
	cs, err := core.ListContacts(ctx)
	if err != nil {
		return err
	}
	top, err := core.ListTopContacts(ctx)
	if err != nil {
		return err
	}
	withPID := 0
	var ids []string
	for _, c := range cs {
		if c.ParticipantID != "" {
			withPID++
			if len(ids) < 50 {
				ids = append(ids, c.ParticipantID)
			}
		}
	}
	fmt.Printf("contacts=%d with_participant_id=%d top=%d\n", len(cs), withPID, len(top))
	if *thumbs && len(ids) > 0 {
		t, err := core.Thumbnails(ctx, ids)
		if err != nil {
			return err
		}
		have := 0
		for _, b := range t {
			if len(b) > 0 {
				have++
			}
		}
		fmt.Printf("thumbnails requested=%d with_photo=%d\n", len(ids), have)
	}
	return nil
}
