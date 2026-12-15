// kcli is kMessage's dev tool. It runs the same engine the app runs
// (engine.go), looks at what a data folder holds without disturbing the app
// that is using it, and has the tools of the protocol survey (probe.go).
// Run it without arguments for the list of commands.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/rs/zerolog"

	"kmessage/core/db"
	kcore "kmessage/core/gm"
	"kmessage/core/importer"
)

var (
	dataDir  = flag.String("data", kcore.DefaultDataDir(), "data folder (sign-in, database)")
	logLevel = flag.String("loglevel", "warn", "libgm/core log level: trace|debug|info|warn|error")
	asJSON   = flag.Bool("json", false, "print raw JSON instead of human-readable output")
)

func usage() {
	fmt.Fprintf(os.Stderr, `kcli — kMessage dev tool

usage: kcli [global flags] <command> [args]

commands:
  pair -cookies FILE           pair via Google account (cookies exported from a private browser window)
  status                       show session info and connection state
  unpair                       remove this device from the account and delete local session

the engine (the same one the app runs), on the data folder given with -data:
  sync [-archive] [-history] [-tail]
                               run it against the phone until it has caught up (reads only; see -session)
  send CONV TEXT... [-file PATH]
                               send a message (or a file) through the outbox and wait until the phone has it
  react MSGID EMOJI            add the reaction, or remove it if it is already there

what is stored (no phone needed; works beside a running kMessage, read-only):
  chats [-folder F] [-show]    the chat lists (F = inbox|archive|spam)
  thread CONV [-n N] [-show]   a chat's newest messages
  search TEXT... [-conv ID]    search messages and chat names (text shown only with -show)
  export CONV [-out FILE]      write a conversation to a file, one JSON object per line
  diff OLD_CACHE.DB            compare with the previous version's cache
  dbcheck                      check the SQLite built into this binary
  import                       move the previous version's cache.db in -data into the new database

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
		if previousAppRunning(*dataDir) {
			err = fmt.Errorf("a kMessage is running with %s: quit it first (the import removes the cache it is using)", *dataDir)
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
	case "thread":
		err = cmdThread(ctx, log, args)
	case "send":
		err = cmdSend(ctx, log, args)
	case "react":
		err = cmdReact(ctx, log, args)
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
	return nil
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

func trunc(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n-1]) + "…"
}

func oneLine(s string) string { return strings.ReplaceAll(s, "\n", " ⏎ ") }
