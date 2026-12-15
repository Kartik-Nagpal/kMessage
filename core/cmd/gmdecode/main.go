// gmdecode decodes traffic recorded from messages.google.com: the requests
// the web client sends to the phone and what it receives back.
//
// It needs the page's two request keys (localStorage g_crypto_msg_enc_key and
// g_crypto_msg_hmac, base64) in a JSON file: {"aes":"…","hmac":"…"}.
//
//	gmdecode -keys keys.json capture.jsonl      # a recording: one JSON object per line
//	gmdecode -keys keys.json -out body.json     # one SendMessage request body
//	gmdecode -keys keys.json -in stream.txt     # one ReceiveMessages response body
//
// A recording line is {"t":<ms>,"dir":"out"|"in","url":"…","body":"…"}; "in"
// bodies are stream text (any number of items, the last may be cut off).
//
// Strings and bytes are printed as lengths unless -show is given, so output
// can be read and quoted without message text, names, numbers or keys in it.
// Recordings and key files hold account secrets: keep them out of the repo.
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"go.mau.fi/mautrix-gmessages/pkg/libgm/crypto"
	"go.mau.fi/mautrix-gmessages/pkg/libgm/gmproto"

	"kmessage/core/gmraw"
)

var (
	keysPath = flag.String("keys", "", "JSON file with the page's keys: {\"aes\":\"<base64>\",\"hmac\":\"<base64>\"}")
	outPath  = flag.String("out", "", "decode one SendMessage request body from this file")
	inPath   = flag.String("in", "", "decode one ReceiveMessages response body from this file")
	show     = flag.Bool("show", false, "print string and bytes values (default: lengths only)")
	only     = flag.String("only", "", "only these actions, comma separated (names or numbers, e.g. UPDATE_CONVERSATION,16)")
	quiet    = flag.Bool("quiet", false, "headers only, no payload dump")
	noNoise  = flag.Bool("no-noise", true, "leave out heartbeats, acks and activity pings")
)

func main() {
	flag.Parse()
	keys, err := loadKeys(*keysPath)
	if err != nil {
		fatal(err)
	}
	switch {
	case *outPath != "":
		body, err := os.ReadFile(*outPath)
		if err != nil {
			fatal(err)
		}
		printOut(0, body, keys)
	case *inPath != "":
		body, err := os.ReadFile(*inPath)
		if err != nil {
			fatal(err)
		}
		printIn(0, body, keys)
	case flag.NArg() == 1:
		if err := decodeRecording(flag.Arg(0), keys); err != nil {
			fatal(err)
		}
	default:
		flag.Usage()
		os.Exit(2)
	}
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, "error:", err)
	os.Exit(1)
}

func loadKeys(path string) (*crypto.AESCTRHelper, error) {
	if path == "" {
		return nil, fmt.Errorf("-keys is required")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var k struct{ AES, HMAC string }
	if err := json.Unmarshal(raw, &k); err != nil {
		return nil, fmt.Errorf("%s: %w", path, err)
	}
	aes, err1 := b64(k.AES)
	mac, err2 := b64(k.HMAC)
	if err1 != nil || err2 != nil || len(aes) != 32 || len(mac) != 32 {
		return nil, fmt.Errorf("%s: aes and hmac must each be 32 bytes, base64", path)
	}
	return &crypto.AESCTRHelper{AESKey: aes, HMACKey: mac}, nil
}

func b64(s string) ([]byte, error) {
	s = strings.TrimSpace(s)
	if b, err := base64.StdEncoding.DecodeString(s); err == nil {
		return b, nil
	}
	return base64.RawURLEncoding.DecodeString(strings.TrimRight(s, "="))
}

type line struct {
	T    int64  `json:"t"`
	Dir  string `json:"dir"`
	URL  string `json:"url"`
	Body string `json:"body"`
	Note string `json:"note"`
}

func decodeRecording(path string, keys *crypto.AESCTRHelper) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 256<<20)
	// A stream arrives in pieces; keep what's left of each URL's last piece.
	pending := map[string]string{}
	for sc.Scan() {
		var l line
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			continue
		}
		switch l.Dir {
		case "note":
			fmt.Printf("\n===== %s %s =====\n", stamp(l.T), l.Note)
		case "out":
			if strings.Contains(l.URL, "/SendMessage") {
				printOut(l.T, []byte(l.Body), keys)
			} else if !*noNoise || !strings.Contains(l.URL, "/AckMessages") {
				fmt.Printf("%s -> %s (%d bytes)\n", stamp(l.T), tail(l.URL), len(l.Body))
			}
		case "in":
			if !strings.Contains(l.URL, "/ReceiveMessages") {
				continue
			}
			text := pending[l.URL] + l.Body
			items := gmraw.SplitStream(wrap(text))
			for _, it := range items {
				printItem(l.T, it, keys)
			}
			// Keep only the unfinished tail.
			if len(items) > 0 {
				last := items[len(items)-1]
				if i := strings.LastIndex(text, string(last)); i >= 0 {
					text = text[i+len(last):]
				}
			}
			pending[l.URL] = text
		}
	}
	return sc.Err()
}

// wrap makes a stream piece parse from the top: a piece after the first
// lacks the opening "[[".
func wrap(text string) []byte {
	// The stream opens with "[[" and each item (a LongPollingPayload, whose
	// first field is never set) starts "[null", so only the very first piece
	// starts "[[[".
	t := strings.TrimLeft(text, ", \n")
	if strings.HasPrefix(t, "[[[") {
		return []byte(t)
	}
	return []byte("[[" + t)
}

func stamp(ms int64) string {
	if ms == 0 {
		return "        "
	}
	return time.UnixMilli(ms).Format("15:04:05.000")
}

func tail(url string) string {
	if i := strings.LastIndex(url, "/"); i >= 0 {
		return url[i+1:]
	}
	return url
}

func wanted(a gmproto.ActionType) bool {
	if *only == "" {
		return !(*noNoise && a == gmproto.ActionType_NOTIFY_DITTO_ACTIVITY)
	}
	for _, w := range strings.Split(*only, ",") {
		w = strings.TrimSpace(w)
		if strings.EqualFold(w, a.String()) || w == fmt.Sprint(int32(a)) {
			return true
		}
	}
	return false
}

func printOut(t int64, body []byte, keys *crypto.AESCTRHelper) {
	d, err := gmraw.DecodeOutgoing(body, keys)
	if d == nil {
		fmt.Printf("%s -> undecodable request: %v\n", stamp(t), err)
		return
	}
	if !wanted(d.Action) {
		return
	}
	printDecoded(t, d, err)
}

func printIn(t int64, body []byte, keys *crypto.AESCTRHelper) {
	for _, it := range gmraw.SplitStream(body) {
		printItem(t, it, keys)
	}
}

func printItem(t int64, item []byte, keys *crypto.AESCTRHelper) {
	d, err := gmraw.DecodeIncoming(item, keys)
	if d == nil {
		fmt.Printf("%s <- undecodable item: %v\n", stamp(t), err)
		return
	}
	if d.Kind != "rpc" {
		if !*noNoise {
			fmt.Printf("%s %s\n", stamp(t), d.Header())
		}
		return
	}
	if !wanted(d.Action) {
		return
	}
	printDecoded(t, d, err)
}

func printDecoded(t int64, d *gmraw.Decoded, err error) {
	fmt.Printf("%s %s\n", stamp(t), d.Header())
	if err != nil {
		fmt.Printf("    ! %v\n", err)
		return
	}
	if *quiet {
		return
	}
	for _, f := range gmraw.Fields(d.Payload, gmraw.Options{Redact: !*show}) {
		mark := "   "
		for _, u := range d.Unknown {
			if u.Path == f.Path {
				mark = " ? " // not in libgm's definition of this message
				break
			}
		}
		fmt.Printf("   %s%s\n", mark, f)
	}
}
