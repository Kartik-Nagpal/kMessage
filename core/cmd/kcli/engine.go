package main

// Commands that run kMessage's engine itself, the same one the app runs,
// on the data folder given with -data.

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/api"
	"kmessage/core/engine"
	kcore "kmessage/core/gm"
	"kmessage/core/importer"
)

var sessionDir = flag.String("session", "", "use the sign-in of the kMessage in this other data folder, without writing there. Meant for commands that only read from the phone (sync, list, history, raw, sniff).")

// host is an engine running inside kcli.
type host struct {
	eng *engine.Engine
	srv *api.Server
	q   *api.Queue
}

// startEngine opens the engine on -data. Offline: only what is stored is
// read, without taking the data folder or writing to it, so it works beside
// a running kMessage.
func startEngine(ctx context.Context, log zerolog.Logger, offline bool, history ...bool) (*host, error) {
	if !offline {
		if err := os.MkdirAll(*dataDir, 0o700); err != nil {
			return nil, err
		}
	}
	// Opening the engine on a folder that still has the previous version's
	// cache would move it into the new database and delete it. The app does
	// that on its first start; a tool must never do it as a side effect, least
	// of all under a previous version that is still running on the folder.
	if !offline && importer.Needed(*dataDir) {
		return nil, fmt.Errorf("%s has the previous version's data (cache.db), not moved over yet: start kMessage once, or run \"kcli import\" with kMessage closed; -data names another folder", *dataDir)
	}
	signIn := *dataDir
	if *sessionDir != "" {
		signIn = *sessionDir
	}
	core := kcore.New(signIn, log)
	core.Store.Keys = kcore.OSKeySource(signIn)
	core.Store.ReadOnly = *sessionDir != ""
	h := &host{srv: api.NewServer(), q: api.NewQueue()}
	h.eng = engine.New(engine.Options{
		Dir: *dataDir, Phone: core, Queue: h.q, Log: log, Desktop: true, ReadOnly: offline, Guest: *sessionDir != "", NoHistory: len(history) == 0 || !history[0],
	})
	h.eng.Register(h.srv)
	if _, err := h.eng.Open(ctx, api.OpenParams{}); err != nil {
		return nil, err
	}
	return h, nil
}

// ask makes one of the engine's quick calls.
func ask[R any](ctx context.Context, h *host, method string, params any) (R, error) {
	var zero R
	raw, err := json.Marshal(params)
	if err != nil {
		return zero, err
	}
	res := h.srv.Call(ctx, method, raw)
	if !res.OK {
		return zero, errors.New(res.Error)
	}
	out, ok := res.Result.(R)
	if !ok {
		return zero, fmt.Errorf("%s answered %T", method, res.Result)
	}
	return out, nil
}

// settle waits until the engine is connected and has stopped asking the
// phone for things.
func settle(ctx context.Context, h *host, max time.Duration) error {
	deadline := time.Now().Add(max)
	quiet := 0
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
		st := h.eng.Status()
		if st.Conn == api.ConnSignedOut || st.Conn == api.ConnSessionLocked {
			return fmt.Errorf("can't connect: %s", st.Conn)
		}
		if st.Conn == api.ConnConnected && h.eng.Idle() {
			if quiet++; quiet >= 8 {
				return nil
			}
		} else {
			quiet = 0
		}
	}
	return fmt.Errorf("not caught up after %v (connection: %s)", max, h.eng.Status().Conn)
}

// cmdSync runs the engine against the phone until it has caught up, and
// says what it holds. With -tail it keeps running and prints what changes.
func cmdSync(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("sync", flag.ExitOnError)
	wait := fs.Duration("wait", 90*time.Second, "how long to wait for the first catch-up")
	tail := fs.Bool("tail", false, "keep running and print what changes")
	archive := fs.Bool("archive", false, "also read the archive and spam folders")
	history := fs.Bool("history", false, "also download message history in the background (use with -tail; the same download the app runs)")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	h, err := startEngine(ctx, log, false, *history)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	if !h.eng.Status().HasSession {
		return errors.New("not paired: no sign-in in this data folder (see -session)")
	}
	begin := time.Now()
	if err := settle(ctx, h, *wait); err != nil {
		return err
	}
	if *archive {
		for _, spam := range []bool{false, true} {
			if _, err := ask[api.None](ctx, h, "refreshFolder", api.FlagParams{On: spam}); err != nil {
				return err
			}
		}
		if err := settle(ctx, h, *wait); err != nil {
			return err
		}
	}
	fmt.Printf("caught up in %.1fs\n", time.Since(begin).Seconds())
	if err := printSummary(ctx, h); err != nil {
		return err
	}
	if !*tail {
		return nil
	}
	fmt.Println("watching (Ctrl-C to stop)…")
	for ctx.Err() == nil {
		ev, ok := h.q.Next(time.Second)
		if !ok {
			continue
		}
		switch {
		case ev.Dirty != nil:
			if p := h.eng.Status().History; *history && slices.Contains(ev.Dirty.Scopes, "progress") {
				fmt.Printf("%s history: %s, %d/%d chats, %d messages\n", time.Now().Format(time.TimeOnly), p.Phase, p.ChatsDone, p.ChatsTotal, p.MessagesStored)
				continue
			}
			fmt.Printf("%s changed: %v\n", time.Now().Format(time.TimeOnly), ev.Dirty.Scopes)
		case ev.Effect != nil:
			fmt.Printf("%s effect: %s\n", time.Now().Format(time.TimeOnly), ev.Effect.Type)
		}
	}
	return nil
}

func printSummary(ctx context.Context, h *host) error {
	st := h.eng.Status()
	fmt.Printf("connection: %s   unread chats: %d\n", st.Conn, st.UnreadChats)
	for _, f := range []api.Folder{api.FolderInbox, api.FolderArchive, api.FolderSpam} {
		l, err := ask[api.ChatList](ctx, h, "chatList", api.ChatListParams{Folder: f})
		if err != nil {
			return err
		}
		unread, muted := 0, 0
		for _, c := range append(l.Pinned, l.Chats...) {
			if c.Unread {
				unread++
			}
			if c.Muted {
				muted++
			}
		}
		fmt.Printf("%-8s %5d chats  %d pinned  %d unread  %d muted\n", f, len(l.Chats)+len(l.Pinned), len(l.Pinned), unread, muted)
	}
	return nil
}

// cmdChats lists what is stored, without connecting. Names and previews are
// printed only with -show.
func cmdChats(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("chats", flag.ExitOnError)
	folder := fs.String("folder", "inbox", "inbox|archive|spam")
	n := fs.Int("n", 30, "how many")
	show := fs.Bool("show", false, "print names and previews")
	if _, err := parseInterleaved(fs, args); err != nil {
		return err
	}
	h, err := startEngine(ctx, log, true)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	l, err := ask[api.ChatList](ctx, h, "chatList", api.ChatListParams{Folder: api.Folder(*folder)})
	if err != nil {
		return err
	}
	if *asJSON {
		printJSON(l)
		return nil
	}
	for i, c := range append(l.Pinned, l.Chats...) {
		if i == *n {
			break
		}
		flags := ""
		for _, f := range []struct {
			on bool
			s  string
		}{{c.Pinned, "pin"}, {c.Unread, "unread"}, {c.Muted, "muted"}, {c.IsGroup, "group"}, {c.IsRCS, "rcs"}} {
			if f.on {
				flags += " " + f.s
			}
		}
		name := fmt.Sprintf("(name: %d chars)", len([]rune(c.Name)))
		if *show {
			name = c.Name + "  " + trunc(oneLine(c.Preview), 40)
		}
		fmt.Printf("%-24s %s  %s%s\n", c.ID, c.LastMessageAt.Local().Format("2006-01-02 15:04"), name, flags)
	}
	return printSummary(ctx, h)
}

// cmdDiff compares what the engine holds (in -data) with the old app's
// cache, which is only read. Both having been in step with the same phone
// at about the same time, differences point at a sync bug in one of them.
// Chat ids and field names are printed, never names or text.
func cmdDiff(ctx context.Context, log zerolog.Logger, args []string) error {
	if len(args) != 1 {
		return errors.New("usage: kcli diff OLD_CACHE.DB")
	}
	old, err := sql.Open("sqlite3", "file:"+args[0]+"?mode=ro&_busy_timeout=5000")
	if err != nil {
		return err
	}
	defer old.Close()
	type flags struct {
		Name          string    `json:"name"`
		Unread        bool      `json:"unread"`
		Archived      bool      `json:"archived"`
		Blocked       bool      `json:"blocked"`
		Deleted       bool      `json:"deleted"`
		LastMessageAt time.Time `json:"lastMessageAt"`
		LastMessageID string    `json:"lastMessageId"`
	}
	was := map[string]flags{}
	rows, err := old.QueryContext(ctx, `SELECT id, json FROM conversations`)
	if err != nil {
		return fmt.Errorf("reading the old cache: %w", err)
	}
	for rows.Next() {
		var id, raw string
		var f flags
		if err := rows.Scan(&id, &raw); err != nil {
			rows.Close()
			return err
		}
		if json.Unmarshal([]byte(raw), &f) == nil {
			was[id] = f
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}

	h, err := startEngine(ctx, log, true)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	now := map[string]api.Chat{}
	for _, f := range []api.Folder{api.FolderInbox, api.FolderArchive, api.FolderSpam} {
		l, err := ask[api.ChatList](ctx, h, "chatList", api.ChatListParams{Folder: f})
		if err != nil {
			return err
		}
		for _, c := range append(l.Pinned, l.Chats...) {
			now[c.ID] = c
		}
	}

	var lines []string
	same, differ, onlyOld, onlyNew := 0, 0, 0, 0
	for id, o := range was {
		n, ok := now[id]
		if !ok {
			if !o.Deleted {
				onlyOld++
				lines = append(lines, fmt.Sprintf("%-24s only in the old cache (archived=%v blocked=%v, last %s)", id, o.Archived, o.Blocked, o.LastMessageAt.Local().Format("2006-01-02 15:04")))
			}
			continue
		}
		var diffs []string
		note := func(field string, a, b any) {
			if a != b {
				diffs = append(diffs, fmt.Sprintf("%s old=%v new=%v", field, a, b))
			}
		}
		if o.Deleted {
			diffs = append(diffs, "deleted in the old cache, present in the new")
		}
		note("archived", o.Archived, n.Archived)
		note("blocked", o.Blocked, n.Blocked)
		note("unread", o.Unread, n.Unread)
		note("name-changed", false, o.Name != n.Name)
		note("lastMessageId", o.LastMessageID, n.LastMessageID)
		if len(diffs) == 0 {
			same++
			continue
		}
		differ++
		for _, d := range diffs {
			lines = append(lines, fmt.Sprintf("%-24s %s", id, d))
		}
	}
	for id := range now {
		if _, ok := was[id]; !ok {
			onlyNew++
			lines = append(lines, fmt.Sprintf("%-24s only in the new database", id))
		}
	}
	sort.Strings(lines)
	for _, l := range lines {
		fmt.Println(l)
	}
	fmt.Printf("\n%d chats agree, %d differ, %d only in the old cache, %d only in the new database\n",
		same, differ, onlyOld, onlyNew)
	return nil
}

// cmdSearch searches what is stored, without connecting. Text is printed
// only with -show.
func cmdSearch(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("search", flag.ExitOnError)
	conv := fs.String("conv", "", "search only this conversation")
	n := fs.Int("n", 20, "how many hits")
	show := fs.Bool("show", false, "print the matching text")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) == 0 {
		return errors.New("usage: kcli search TEXT... [-conv ID] [-n N] [-show]")
	}
	h, err := startEngine(ctx, log, true)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	begin := time.Now()
	res, err := ask[api.SearchResults](ctx, h, "search", api.SearchParams{Query: strings.Join(pos, " "), ConvID: *conv, Limit: *n})
	if err != nil {
		return err
	}
	took := time.Since(begin)
	if *asJSON {
		printJSON(res)
		return nil
	}
	for _, c := range res.Chats {
		name := fmt.Sprintf("(name: %d chars)", len([]rune(c.Name)))
		if *show {
			name = c.Name
		}
		fmt.Printf("chat    %-24s %s\n", c.ID, name)
	}
	for _, hit := range res.Messages {
		text := fmt.Sprintf("(%d chars)", len([]rune(hit.Message.Text)))
		if *show {
			text = oneLine(strings.NewReplacer("\x01", "[", "\x02", "]").Replace(hit.Snippet))
		}
		fmt.Printf("message %-24s %s  %s\n", hit.Message.ConvID, hit.Message.At.Local().Format("2006-01-02 15:04"), text)
	}
	fmt.Printf("%d chats, %d messages in %.1f ms\n", len(res.Chats), len(res.Messages), float64(took.Microseconds())/1000)
	return nil
}

// cmdExport writes every stored message of a conversation to a file, one
// JSON object per line, oldest first. No phone needed.
func cmdExport(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("export", flag.ExitOnError)
	out := fs.String("out", "", "file to write (default: <conversation id>.jsonl in the current folder)")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) != 1 {
		return errors.New("usage: kcli export CONV [-out FILE]")
	}
	h, err := startEngine(ctx, log, true)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	var all []api.Message
	before := ""
	for {
		w, err := ask[api.ThreadWindow](ctx, h, "threadWindow", api.ThreadWindowParams{ConvID: pos[0], Before: before, Limit: 200})
		if err != nil {
			return err
		}
		if len(w.Messages) == 0 {
			break
		}
		all = append(all, w.Messages...)
		before = w.Messages[len(w.Messages)-1].ID
	}
	path := *out
	if path == "" {
		path = pos[0] + ".jsonl"
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o600)
	if err != nil {
		return err
	}
	enc := json.NewEncoder(f)
	for i := len(all) - 1; i >= 0; i-- {
		if err := enc.Encode(all[i]); err != nil {
			f.Close()
			return err
		}
	}
	if err := f.Close(); err != nil {
		return err
	}
	fmt.Printf("wrote %d messages to %s\n", len(all), path)
	return nil
}

// cmdThread prints a chat's newest stored messages. Text only with -show.
func cmdThread(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("thread", flag.ExitOnError)
	n := fs.Int("n", 30, "how many")
	show := fs.Bool("show", false, "print the text")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) != 1 {
		return errors.New("usage: kcli thread CONV [-n N] [-show]")
	}
	h, err := startEngine(ctx, log, true)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	w, err := ask[api.ThreadWindow](ctx, h, "threadWindow", api.ThreadWindowParams{ConvID: pos[0], Limit: min(*n, 200)})
	if err != nil {
		return err
	}
	if *asJSON {
		printJSON(w)
		return nil
	}
	for i := len(w.Messages) - 1; i >= 0; i-- {
		m := w.Messages[i]
		who := "them"
		if m.FromMe {
			who = "me"
		}
		text := fmt.Sprintf("(%d chars, %d attachments)", len([]rune(m.Text)), len(m.Attachments))
		if *show {
			text = trunc(oneLine(m.Text), 100)
		}
		fmt.Printf("%s  %-4s %-9s %s  %s\n", m.At.Local().Format("2006-01-02 15:04"), who, m.Status, m.ID, text)
	}
	fmt.Printf("%d messages shown, %d waiting, %d scheduled; reached the start: %v\n", len(w.Messages), len(w.Pending), len(w.Scheduled), w.ReachedStart)
	return nil
}

// cmdSend sends a message (or a file) the way the app does: through the
// outbox, waiting until the phone's own copy of it has been seen.
func cmdSend(ctx context.Context, log zerolog.Logger, args []string) error {
	fs := flag.NewFlagSet("send", flag.ExitOnError)
	file := fs.String("file", "", "send this file (the text, if any, follows it)")
	pos, err := parseInterleaved(fs, args)
	if err != nil {
		return err
	}
	if len(pos) < 1 || (len(pos) < 2 && *file == "") {
		return errors.New("usage: kcli send CONV TEXT... [-file PATH]")
	}
	if *sessionDir != "" {
		return errors.New("send needs kcli's own pairing: a visitor on another kMessage's sign-in (-session) only reads")
	}
	conv, text := pos[0], strings.Join(pos[1:], " ")
	h, err := startEngine(ctx, log, false)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	if err := settle(ctx, h, 60*time.Second); err != nil {
		return err
	}
	if *file != "" {
		if _, err := ask[api.Draft](ctx, h, "addDraftFiles", api.DraftFilesParams{ConvID: conv, Paths: []string{*file}}); err != nil {
			return err
		}
	}
	if _, err := ask[api.None](ctx, h, "setDraft", api.SetDraftParams{ConvID: conv, Text: text}); err != nil {
		return err
	}
	if _, err := ask[api.None](ctx, h, "sendDraft", api.SendDraftParams{ConvID: conv}); err != nil {
		return err
	}
	deadline := time.Now().Add(3 * time.Minute)
	for time.Now().Before(deadline) {
		w, err := ask[api.ThreadWindow](ctx, h, "threadWindow", api.ThreadWindowParams{ConvID: conv, Limit: 5})
		if err != nil {
			return err
		}
		if len(w.Pending) == 0 {
			fmt.Println("sent: the phone has it")
			return nil
		}
		for _, m := range w.Pending {
			if m.Status == api.StatusFailed {
				return fmt.Errorf("not delivered: %s", m.Error)
			}
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(500 * time.Millisecond):
		}
	}
	return errors.New("still waiting for the phone to confirm it after 3 minutes (it stays in the outbox)")
}

// cmdReact toggles a reaction on a stored message.
func cmdReact(ctx context.Context, log zerolog.Logger, args []string) error {
	if len(args) != 2 {
		return errors.New("usage: kcli react MSGID EMOJI")
	}
	if *sessionDir != "" {
		return errors.New("react needs kcli's own pairing: a visitor on another kMessage's sign-in (-session) only reads")
	}
	h, err := startEngine(ctx, log, false)
	if err != nil {
		return err
	}
	defer h.eng.Shutdown()
	if err := settle(ctx, h, 60*time.Second); err != nil {
		return err
	}
	if _, err := ask[api.None](ctx, h, "react", api.ReactParams{MessageID: args[0], Emoji: args[1]}); err != nil {
		return err
	}
	time.Sleep(3 * time.Second) // the request goes out in the background
	return nil
}
