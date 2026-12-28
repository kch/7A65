package main

import (
	"fmt"
	"io"
	"strconv"
	"strings"
	"unicode"
)

// palette holds the escape codes for one output; all empty for plain text.
type palette struct {
	bold, dim, cyan, green, yellow, red, reset string
}

func newPalette(color bool) palette {
	if !color {
		return palette{}
	}
	return palette{"\x1b[1m", "\x1b[2m", "\x1b[36m", "\x1b[32m", "\x1b[33m", "\x1b[31m", "\x1b[0m"}
}

// render writes one file's tags for a person to read.
func render(w io.Writer, r FileResult, color bool) {
	p := newPalette(color)
	fmt.Fprintf(w, "%s%s%s %s%s%s\n", p.bold, clean(r.Path), p.reset, p.dim, bytesText(uint64(r.Size)), p.reset)
	if r.Error != "" {
		fmt.Fprintf(w, "  %serror: %s%s\n", p.red, clean(r.Error), p.reset)
		return
	}
	if len(r.Tags) == 0 {
		fmt.Fprintf(w, "  %sno ID3 tags%s\n", p.dim, p.reset)
	}
	for _, t := range r.Tags {
		renderTag(w, p, t)
	}
	for _, n := range r.Notes {
		fmt.Fprintf(w, "  %s%s%s\n", p.dim, clean(n), p.reset)
	}
}

func renderTag(w io.Writer, p palette, t Tag) {
	name := map[string]string{"id3v2": "ID3v", "id3v1": "ID3v", "id3v1-enhanced": "Enhanced "}[t.Kind] + t.Version
	if t.Kind == "unknown" {
		name = "unknown region"
	}
	info := fmt.Sprintf("at %d, %s", t.Offset, bytesText(uint64(t.Size)))
	if len(t.Flags) > 0 {
		info += ", " + strings.Join(t.Flags, ", ")
	}
	fmt.Fprintf(w, "  %s%s%s %s%s%s\n", p.cyan, name, p.reset, p.dim, info, p.reset)

	field := func(label, value string) {
		if value != "" {
			fmt.Fprintf(w, "    %s%-12s%s %s\n", p.dim, label, p.reset, clean(value))
		}
	}
	c := t.Clean
	field("title", str(c.Title))
	field("artist", str(c.Artist))
	field("album", str(c.Album))
	field("album artist", str(c.AlbumArtist))
	field("track", position(c.Track, c.TrackTotal))
	field("disc", position(c.Disc, c.DiscTotal))
	field("date", str(c.Date))
	field("genre", strings.Join(c.Genres, ", "))
	field("comment", str(c.Comment))
	field("bpm", str(c.BPM))
	field("key", str(c.Key))
	if c.Compilation != nil {
		field("compilation", map[bool]string{true: "yes", false: "no"}[*c.Compilation])
	}
	if c.Rating != nil && c.Stars != nil {
		field("rating", fmt.Sprintf("%s%s (%d)", strings.Repeat("★", int(*c.Stars)), strings.Repeat("☆", 5-int(*c.Stars)), *c.Rating))
	}

	if len(t.Frames) > 0 && t.Kind == "id3v2" {
		fmt.Fprintf(w, "    %sframes%s\n", p.dim, p.reset)
		for _, f := range t.Frames {
			extra := ""
			if len(f.Flags) > 0 {
				extra = " " + p.dim + "[" + strings.Join(f.Flags, ", ") + "]" + p.reset
			}
			fmt.Fprintf(w, "    %s%-4s%s  %s%s\n", p.green, clean(f.ID), p.reset, clean(frameText(f)), extra)
			for _, m := range f.Warnings {
				fmt.Fprintf(w, "          %s! %s%s\n", p.yellow, clean(m), p.reset)
			}
		}
	}
	for _, m := range t.Warnings {
		fmt.Fprintf(w, "    %s! %s%s\n", p.yellow, clean(m), p.reset)
	}
}

// frameText is a one-line summary of a frame's content.
func frameText(f Frame) string {
	quote := func(s string) string { return strconv.Quote(s) }
	switch f.Type {
	case "text", "field":
		return strings.Join(f.Values, " / ")
	case "user-text":
		return quote(str(f.Desc)) + ": " + strings.Join(f.Values, " / ")
	case "comment", "lyrics":
		s := "[" + f.Lang + "] "
		if d := str(f.Desc); d != "" {
			s += d + ": "
		}
		return s + f.Text
	case "picture":
		s := fmt.Sprintf("%s, %s, %s", f.PictureName, f.Mime, bytesText(num(f.DataSize)))
		if d := str(f.Desc); d != "" {
			s += ", " + quote(d)
		}
		return s
	case "url":
		return f.URL
	case "user-url":
		return quote(str(f.Desc)) + ": " + f.URL
	case "popularimeter":
		return fmt.Sprintf("%s rating %d, played %d", f.Email, num(f.Rating), num(f.Count))
	case "owned":
		return fmt.Sprintf("%s, %s: %s", f.Owner, bytesText(num(f.DataSize)), f.Preview)
	case "object":
		return fmt.Sprintf("%s %s, %s", f.Mime, quote(f.File), bytesText(num(f.DataSize)))
	case "compressed":
		return fmt.Sprintf("compressed, %s, not decoded", bytesText(uint64(f.Size)))
	case "encrypted":
		return fmt.Sprintf("encrypted, %s, not decoded", bytesText(uint64(f.Size)))
	default:
		return fmt.Sprintf("%s: %s", bytesText(uint64(f.Size)), f.Preview)
	}
}

// clean makes tag text safe for a terminal: control characters, escape
// sequences included, are shown as escapes instead of being sent through.
func clean(s string) string {
	if strings.IndexFunc(s, func(r rune) bool { return unicode.IsControl(r) }) < 0 {
		return s
	}
	var b strings.Builder
	for _, r := range s {
		if unicode.IsControl(r) {
			q := strconv.QuoteRune(r)
			b.WriteString(q[1 : len(q)-1])
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func str(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func num(n *uint64) uint64 {
	if n == nil {
		return 0
	}
	return *n
}

func position(n, total *uint64) string {
	switch {
	case n != nil && total != nil:
		return fmt.Sprintf("%d/%d", *n, *total)
	case n != nil:
		return strconv.FormatUint(*n, 10)
	case total != nil:
		return fmt.Sprintf("?/%d", *total)
	}
	return ""
}

func bytesText(n uint64) string {
	switch {
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1f KB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d B", n)
}
