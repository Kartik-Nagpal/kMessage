// Package gmraw holds protocol-survey helpers: a field-number dump of any
// protobuf payload (so fields libgm doesn't know still show), and decoding of
// requests and long-poll items captured from messages.google.com.
//
// Nothing in the app uses it; kcli and gmdecode do.
package gmraw

import (
	"fmt"
	"sort"
	"strings"
	"unicode/utf8"

	"google.golang.org/protobuf/encoding/protowire"
)

// Field is one leaf of a decoded payload. Path is the chain of field numbers
// from the root ("20[1].3": third field of the second repeated field 20).
type Field struct {
	Path  string
	Kind  string // varint | fixed32 | fixed64 | str | bytes | msg (empty message)
	Value string
}

func (f Field) String() string { return f.Path + " " + f.Kind + " " + f.Value }

// Options controls how values are printed.
type Options struct {
	// Redact replaces string and bytes contents with their length, so a dump
	// can be read (and pasted into notes) without message text, names,
	// numbers or keys in it. Numbers are structure and stay.
	Redact bool
}

// Fields flattens a protobuf payload into leaves, in wire order. Bytes that
// parse as a non-empty message are descended into; that is a guess (a string
// can look like a message), which is why Kind says what was assumed.
func Fields(b []byte, o Options) []Field {
	var out []Field
	walk(b, "", o, &out, 0)
	return out
}

// Dump is Fields, one per line.
func Dump(b []byte, o Options) string {
	var sb strings.Builder
	for _, f := range Fields(b, o) {
		sb.WriteString(f.String())
		sb.WriteByte('\n')
	}
	return sb.String()
}

func walk(b []byte, prefix string, o Options, out *[]Field, depth int) {
	// Repeated fields get an index; count occurrences first.
	total := map[protowire.Number]int{}
	for rest := b; len(rest) > 0; {
		num, typ, n := protowire.ConsumeTag(rest)
		if n < 0 {
			break
		}
		rest = rest[n:]
		m := protowire.ConsumeFieldValue(num, typ, rest)
		if m < 0 {
			break
		}
		rest = rest[m:]
		total[num]++
	}
	seen := map[protowire.Number]int{}
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			*out = append(*out, Field{prefix + "?", "bad", fmt.Sprintf("%d undecodable bytes", len(b))})
			return
		}
		b = b[n:]
		path := fmt.Sprintf("%s%d", prefix, num)
		if total[num] > 1 {
			path = fmt.Sprintf("%s[%d]", path, seen[num])
		}
		seen[num]++
		switch typ {
		case protowire.VarintType:
			v, m := protowire.ConsumeVarint(b)
			if m < 0 {
				return
			}
			b = b[m:]
			*out = append(*out, Field{path, "varint", fmt.Sprint(v)})
		case protowire.Fixed32Type:
			v, m := protowire.ConsumeFixed32(b)
			if m < 0 {
				return
			}
			b = b[m:]
			*out = append(*out, Field{path, "fixed32", fmt.Sprint(v)})
		case protowire.Fixed64Type:
			v, m := protowire.ConsumeFixed64(b)
			if m < 0 {
				return
			}
			b = b[m:]
			*out = append(*out, Field{path, "fixed64", fmt.Sprint(v)})
		case protowire.BytesType:
			v, m := protowire.ConsumeBytes(b)
			if m < 0 {
				return
			}
			b = b[m:]
			switch {
			case len(v) == 0:
				*out = append(*out, Field{path, "msg", "{}"})
			case depth < 24 && looksLikeMessage(v):
				walk(v, path+".", o, out, depth+1)
			case utf8.Valid(v) && printable(v):
				if o.Redact {
					*out = append(*out, Field{path, "str", fmt.Sprintf("<%d chars>", utf8.RuneCount(v))})
				} else {
					*out = append(*out, Field{path, "str", fmt.Sprintf("%q", v)})
				}
			default:
				if o.Redact {
					*out = append(*out, Field{path, "bytes", fmt.Sprintf("<%d bytes>", len(v))})
				} else {
					*out = append(*out, Field{path, "bytes", fmt.Sprintf("%x", v)})
				}
			}
		default:
			m := protowire.ConsumeFieldValue(num, typ, b)
			if m < 0 {
				return
			}
			b = b[m:]
			*out = append(*out, Field{path, "group", "(skipped)"})
		}
	}
}

// looksLikeMessage reports whether b parses completely as protobuf fields
// with plausible field numbers. Text is preferred over a message when the
// bytes are printable and the parse is only barely plausible.
func looksLikeMessage(b []byte) bool {
	fields := 0
	for rest := b; len(rest) > 0; {
		num, typ, n := protowire.ConsumeTag(rest)
		if n < 0 || num <= 0 || num > 4096 || typ == protowire.StartGroupType || typ == protowire.EndGroupType {
			return false
		}
		rest = rest[n:]
		m := protowire.ConsumeFieldValue(num, typ, rest)
		if m < 0 {
			return false
		}
		rest = rest[m:]
		fields++
	}
	if fields == 0 {
		return false
	}
	// Ordinary text (ids, names, numbers) often parses as fields by accident.
	if utf8.Valid(b) && printable(b) && textLike(b) {
		return false
	}
	return true
}

func printable(b []byte) bool {
	for _, r := range string(b) {
		if r < 0x20 && r != '\n' && r != '\t' && r != '\r' {
			return false
		}
	}
	return true
}

// textLike: mostly letters, digits, spaces and common punctuation.
func textLike(b []byte) bool {
	ok := 0
	for _, c := range b {
		if c >= 0x80 || c == ' ' || (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
			strings.IndexByte("+-_.,:;/@()!?'\"=&%#*", c) >= 0 {
			ok++
		}
	}
	return ok*10 >= len(b)*9
}

// Diff compares two dumps of the same message and returns the lines that
// were removed, added or changed, keyed by path.
func Diff(before, after []Field) []string {
	a := map[string]Field{}
	for _, f := range before {
		a[f.Path] = f
	}
	b := map[string]Field{}
	for _, f := range after {
		b[f.Path] = f
	}
	var out []string
	for p, f := range a {
		g, ok := b[p]
		switch {
		case !ok:
			out = append(out, "- "+f.String())
		case g.Kind != f.Kind || g.Value != f.Value:
			out = append(out, fmt.Sprintf("~ %s %s %s -> %s %s", p, f.Kind, f.Value, g.Kind, g.Value))
		}
	}
	for p, g := range b {
		if _, ok := a[p]; !ok {
			out = append(out, "+ "+g.String())
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i][2:] < out[j][2:] })
	return out
}
