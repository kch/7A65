package main

import (
	"cmp"
	"fmt"
	"io"
	"math"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"unicode"
)

// palette holds the escape codes for one output; all empty for plain text.
type palette struct {
	bold, dim, cyan, green, yellow, red, magenta, blue, reset string
}

func newPalette(color bool) palette {
	if !color {
		return palette{}
	}
	return palette{"\x1b[1m", "\x1b[2m", "\x1b[36m", "\x1b[32m", "\x1b[33m", "\x1b[31m", "\x1b[35m", "\x1b[34m", "\x1b[0m"}
}

// render writes one file's tags for a person to read.
func render(w io.Writer, r FileResult, color bool) {
	p := newPalette(color)
	fmt.Fprintf(w, "%s%s%s %s%s%s\n", p.bold, clean(r.Path), p.reset, p.dim, bytesText(uint64(r.Size)), p.reset)
	if r.Error != "" {
		fmt.Fprintf(w, "  %serror: %s%s\n", p.red, clean(r.Error), p.reset)
		return
	}
	if a := r.Audio; a != nil {
		source := ""
		if s := audioSource(*a); s != "" {
			source = fmt.Sprintf(" %s(%s)%s", p.dim, clean(s), p.reset)
		}
		fmt.Fprintf(w, "  %saudio%s %s%s\n", p.cyan, p.reset, clean(audioLine(*a)), source)
	}
	if len(r.Tags) == 0 {
		fmt.Fprintf(w, "  %sno tags%s\n", p.dim, p.reset)
	}
	for _, t := range r.Tags {
		renderTag(w, p, t)
	}
	for _, n := range r.Notes {
		fmt.Fprintf(w, "  %s%s%s\n", p.dim, clean(n), p.reset)
	}
}

func renderTag(w io.Writer, p palette, t Tag) {
	name := tagName(t)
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
	if c.Year != nil {
		field("year", strconv.FormatUint(*c.Year, 10))
	}
	for _, r := range c.Invalid {
		fmt.Fprintf(w, "    %s%-12s%s %s%s%s %s(%s)%s\n", p.dim, r.Field, p.reset, p.red, clean(r.Raw), p.reset, p.dim, invalidNote(r.Field), p.reset)
	}
	for _, b := range c.TooBig {
		fmt.Fprintf(w, "    %s%-12s%s %s(%s, too big to read)%s\n", p.dim, b.Field, p.reset, p.red, bytesText(b.Size), p.reset)
	}
	for _, f := range c.Fixed {
		fmt.Fprintf(w, "    %s%-12s %s, read as %q%s\n", p.dim, "fixed", f.How, clean(f.Raw), p.reset)
	}
	field("genre", strings.Join(c.Genres, ", "))
	field("comment", str(c.Comment))
	field("bpm", str(c.BPM))
	field("key", str(c.Key))
	field("camelot", str(c.Camelot))
	if c.Energy != nil {
		field("energy", strconv.FormatUint(*c.Energy, 10))
	}
	field("dj data", strings.Join(c.DJData, ", "))
	if c.Traktor != nil {
		field("traktor", traktorLine(*c.Traktor))
	}
	field("composer", str(c.Composer))
	field("grouping", str(c.Grouping))
	field("work", str(c.Work))
	field("movement", strings.Trim(position(c.Movement, c.MovementTotal)+" "+str(c.MovementName), " "))
	if c.Pictures > 0 {
		field("pictures", strconv.FormatUint(c.Pictures, 10))
	}
	if c.Lyrics {
		field("lyrics", "yes")
	}
	if c.Compilation != nil {
		field("compilation", map[bool]string{true: "yes", false: "no"}[*c.Compilation])
	}
	if c.Rating != nil && c.Stars != nil {
		field("rating", fmt.Sprintf("%s%s (%d)", strings.Repeat("★", int(*c.Stars)), strings.Repeat("☆", 5-int(*c.Stars)), *c.Rating))
	}

	if len(t.Frames) > 0 {
		// IDs line up: 4 wide for ID3 frames, up to 14 for named fields.
		width := 4
		for _, f := range t.Frames {
			width = min(max(width, len([]rune(f.ID))), 14)
		}
		fmt.Fprintf(w, "    %sframes%s\n", p.dim, p.reset)
		for _, f := range t.Frames {
			extra := ""
			if len(f.Flags) > 0 {
				extra = " " + p.dim + "[" + strings.Join(f.Flags, ", ") + "]" + p.reset
			}
			value := cut(frameText(f))
			fmt.Fprintf(w, "    %s%-*s%s  %s%s\n", p.green, width, clean(f.ID), p.reset, clean(value), extra)
			if f.Traktor != nil {
				for _, m := range traktorMarks(*f.Traktor) {
					fmt.Fprintf(w, "          %s%s%s\n", p.dim, clean(m), p.reset)
				}
			}
			for _, m := range f.Warnings {
				fmt.Fprintf(w, "          %s! %s%s\n", p.yellow, clean(m), p.reset)
			}
		}
	}
	for _, m := range t.Warnings {
		fmt.Fprintf(w, "    %s! %s%s\n", p.yellow, clean(m), p.reset)
	}
}

// maxShown is how much of one FLAC comment the text view prints; programs
// store blobs of many kilobytes there. The JSON keeps the whole value.
const maxShown = 500

// cut shortens s to maxShown characters, saying how long it is.
func cut(s string) string {
	if r := []rune(s); len(r) > maxShown {
		return fmt.Sprintf("%s... (%s)", string(r[:maxShown]), bytesText(uint64(len(s))))
	}
	return s
}

// frameText is a one-line summary of a frame's content.
func frameText(f Frame) string {
	quote := func(s string) string { return strconv.Quote(s) }
	switch f.Type {
	case "text", "field":
		return strings.Join(texts(f.Values), " / ")
	case "user-text":
		return quote(str(f.Desc)) + ": " + strings.Join(texts(f.Values), " / ")
	case "comment", "lyrics":
		s := ""
		if f.Lang != "" {
			s = "[" + f.Lang + "] "
		}
		if d := str(f.Desc); d != "" {
			s += d + ": "
		}
		return s + strings.Join(texts(f.Values), " / ")
	case "picture":
		s := fmt.Sprintf("%s, %s, %s", f.PictureName, f.Mime, bytesText(num(f.DataSize)))
		if d := str(f.Desc); d != "" {
			s += ", " + quote(d)
		}
		if a := f.AfterImage; a != nil {
			s += "; " + afterImageText(a)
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
	case "traktor":
		s := fmt.Sprintf("%s, %s", f.Owner, bytesText(num(f.DataSize)))
		if f.Traktor != nil {
			s += ": " + traktorFrameText(*f.Traktor)
		}
		return s
	case "object":
		return fmt.Sprintf("%s %s, %s", f.Mime, quote(f.File), bytesText(num(f.DataSize)))
	case "compressed":
		if f.DecompressedSize != nil {
			return fmt.Sprintf("zlib-compressed, %s, %s inflated, not decoded", bytesText(num(f.DataSize)), bytesText(*f.DecompressedSize))
		}
		return fmt.Sprintf("zlib-compressed, %s, not decoded", bytesText(num(f.DataSize)))
	case "encrypted":
		return fmt.Sprintf("encrypted, %s, not decoded", bytesText(uint64(f.Size)))
	case "too-big":
		s := fmt.Sprintf("%s of text, too big to read", bytesText(num(f.DataSize)))
		if f.Unsynchronized == "tag" || f.Unsynchronized == "frame" {
			s += ", stored unsynchronized by the " + f.Unsynchronized
		}
		return s
	default:
		if f.Preview == "" {
			return bytesText(uint64(f.Size))
		}
		return fmt.Sprintf("%s: %s", bytesText(uint64(f.Size)), f.Preview)
	}
}

// traktorLine is one line for Traktor's analysis: the tempo to two decimals,
// the key, how many cue points and loops it has, and the day it was
// analyzed. It is empty when the analysis holds none of them.
func traktorLine(a Traktor) string {
	var parts []string
	if a.BPM != nil {
		parts = append(parts, fmt.Sprintf("%.2f BPM", *a.BPM))
	}
	if a.Key != nil {
		parts = append(parts, *a.Key)
	}
	var marks []string
	if n := len(a.Cues); n > 0 {
		marks = append(marks, plural(n, "cue"))
	}
	if n := len(a.Loops); n > 0 {
		marks = append(marks, plural(n, "loop"))
	}
	if len(marks) > 0 {
		parts = append(parts, strings.Join(marks, ", "))
	}
	if a.Analyzed != nil {
		parts = append(parts, "analyzed "+*a.Analyzed)
	}
	return strings.Join(parts, " · ")
}

// traktorFrameText is everything a Traktor frame says, as stored: the
// layout version, the tempo as its 32-bit float reads and its quality, the
// key in both notations, every kind of cue counted, and the analysis day.
func traktorFrameText(a Traktor) string {
	var parts []string
	if a.Version != nil {
		parts = append(parts, fmt.Sprintf("version %d", *a.Version))
	}
	if a.BPM != nil {
		bpm := strconv.FormatFloat(*a.BPM, 'f', -1, 32) + " BPM"
		if a.BPMQuality != nil {
			bpm += fmt.Sprintf(" (quality %d%%)", *a.BPMQuality)
		}
		parts = append(parts, bpm)
	}
	if a.Key != nil && a.Camelot != nil {
		parts = append(parts, *a.Key+" ("+*a.Camelot+")")
	}
	parts = append(parts, fmt.Sprintf("%s, %s, %s", plural(len(a.Cues), "cue"), plural(len(a.Loops), "loop"), plural(len(a.Grid), "grid marker")))
	if a.Analyzed != nil {
		parts = append(parts, "analyzed "+*a.Analyzed)
	}
	return strings.Join(parts, " · ")
}

// traktorMarks is a line for each cue point, loop and grid marker, in the
// order they come in the track: the kind, the time, a loop's length, the
// name, and the hot cue numbered from 1 as Traktor shows it.
func traktorMarks(a Traktor) []string {
	type mark struct {
		start float64
		text  string
	}
	var marks []mark
	add := func(label string, c TraktorCue, loop bool) {
		s := fmt.Sprintf("%-8s %9s", label, clock(c.StartMS))
		if loop {
			s += fmt.Sprintf(" for %.3f s", c.LengthMS/1000)
		}
		if c.Name != "" {
			s += "  " + strconv.Quote(c.Name)
		}
		if c.HotCue != nil {
			s += fmt.Sprintf("  hot cue %d", *c.HotCue+1)
		}
		marks = append(marks, mark{c.StartMS, s})
	}
	for _, c := range a.Grid {
		add("grid", c, false)
	}
	for _, c := range a.Cues {
		add(c.Kind, c, false)
	}
	for _, c := range a.Loops {
		add("loop", c, true)
	}
	slices.SortStableFunc(marks, func(x, y mark) int { return cmp.Compare(x.start, y.start) })
	out := make([]string, len(marks))
	for i, m := range marks {
		out[i] = m.text
	}
	return out
}

// clock is a time in milliseconds as minutes, seconds and milliseconds:
// "1:02.211", "-0:00.012".
func clock(ms float64) string {
	sign := ""
	if ms < 0 {
		sign = "-"
	}
	t := int64(math.Round(math.Abs(ms)))
	return fmt.Sprintf("%s%d:%02d.%03d", sign, t/60000, t%60000/1000, t%1000)
}

// plural is a count with its noun, "1 cue" or "4 cues".
func plural(n int, noun string) string {
	if n == 1 {
		return "1 " + noun
	}
	return fmt.Sprintf("%d %ss", n, noun)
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

// renderBrief writes what iTunes would show for a file: the fields of its
// main tag (see mainTag), then one line naming every tag present. With cover set, the cover art takes a fixed
// coverCols by coverRows cells to the left, as kitty graphics or half blocks.
func renderBrief(w io.Writer, r FileResult, color bool, mode coverMode, terminal bool) {
	p := newPalette(color)
	var lines []line
	add := func(text string, hang int) { lines = append(lines, line{text, hang}) }
	if r.Error != "" {
		add(fmt.Sprintf("%serror: %s%s", p.red, clean(r.Error), p.reset), 2)
	} else if len(r.Tags) == 0 {
		add(fmt.Sprintf("%sno tags%s", p.dim, p.reset), 0)
		if r.Audio != nil {
			add(fmt.Sprintf("%s%-13s%s %s", p.dim, "Audio", p.reset, clean(audioLine(*r.Audio))), 14)
		}
	} else {
		main := mainTag(r.Tags)
		field := func(label, value, color string) {
			if value != "" {
				add(fmt.Sprintf("%s%-13s%s %s%s%s", p.dim, label, p.reset, color, clean(value), p.reset), 14)
			}
		}
		of := func(n, total *uint64) string {
			switch {
			case n != nil && total != nil:
				return fmt.Sprintf("%d of %d", *n, *total)
			case n != nil:
				return strconv.FormatUint(*n, 10)
			case total != nil:
				return fmt.Sprintf("? of %d", *total)
			}
			return ""
		}
		c := main.Clean
		field("Name", str(c.Title), p.bold)
		field("Artist", str(c.Artist), p.yellow)
		field("Album Artist", str(c.AlbumArtist), "")
		field("Album", str(c.Album), "")
		field("Grouping", str(c.Grouping), "")
		field("Composer", str(c.Composer), "")
		field("Work", str(c.Work), "")
		if mv := of(c.Movement, c.MovementTotal); mv != "" || c.MovementName != nil {
			field("Movement", strings.Trim(mv+": "+str(c.MovementName), ": "), "")
		}
		field("Genre", strings.Join(c.Genres, ", "), "")
		for _, r := range c.Invalid {
			label := map[string]string{"date": "Year", "track": "Track", "disc": "Disc", "key": "Key", "bpm": "BPM", "energy": "Energy"}[r.Field]
			if label == "" {
				label = r.Field
			}
			add(fmt.Sprintf("%s%-13s%s %s%s%s %s(%s)%s", p.dim, label, p.reset, p.red, clean(r.Raw), p.reset, p.dim, invalidNote(r.Field), p.reset), 14)
		}
		for _, b := range c.TooBig {
			label := briefLabel[b.Field]
			if label == "" {
				label = b.Field
			}
			add(fmt.Sprintf("%s%-13s%s %s(%s, too big to read)%s", p.dim, label, p.reset, p.red, bytesText(b.Size), p.reset), 14)
		}
		if c.Year != nil {
			field("Year", strconv.FormatUint(*c.Year, 10), "")
		}
		field("Track", of(c.Track, c.TrackTotal), "")
		field("Disc", of(c.Disc, c.DiscTotal), "")
		if c.Compilation != nil && *c.Compilation {
			field("Compilation", "yes", "")
		}
		field("BPM", str(c.BPM), "")
		if c.Key != nil {
			key := *c.Key
			if c.Camelot != nil {
				key += " · " + *c.Camelot
			}
			field("Key", key, "")
		}
		if c.Energy != nil {
			field("Energy", strconv.FormatUint(*c.Energy, 10), "")
		}
		// A decoded Traktor analysis gets a line of its own in place of its
		// name among the DJ data.
		dj := c.DJData
		if c.Traktor != nil {
			if line := traktorLine(*c.Traktor); line != "" {
				field("Traktor", line, "")
				dj = slices.DeleteFunc(slices.Clone(dj), func(app string) bool { return app == "Traktor" })
			}
		}
		if len(dj) > 0 {
			field("DJ data", strings.Join(dj, ", "), "")
		}
		field("Comments", str(c.Comment), p.dim)
		if c.Stars != nil {
			field("Rating", strings.Repeat("★", int(*c.Stars))+strings.Repeat("☆", 5-int(*c.Stars)), p.yellow)
		}
		if c.Pictures > 0 {
			field("Artwork", map[bool]string{true: "1 picture", false: fmt.Sprintf("%d pictures", c.Pictures)}[c.Pictures == 1], "")
		}
		if c.Lyrics {
			field("Lyrics", "yes", "")
		}
		if r.Audio != nil {
			field("Audio", audioLine(*r.Audio), "")
		}
		if len(c.Fixed) > 0 {
			var names []string
			for _, f := range c.Fixed {
				names = append(names, f.Field+": "+f.How)
			}
			add(fmt.Sprintf("%s%-13s %s%s", p.dim, "Repaired", strings.Join(names, ", "), p.reset), 14)
		}
		var names []string
		for _, t := range r.Tags {
			names = append(names, tagName(t))
		}
		add(fmt.Sprintf("%s%s%s", p.dim, strings.Join(names, ", "), p.reset), 0)
	}
	dir, base := filepath.Split(clean(r.Path))
	header := fmt.Sprintf("%s%s%s%s %s%s", p.dim, dir, p.reset+p.dim+p.cyan, base, p.reset+p.dim+bytesText(uint64(r.Size)), p.reset)
	// Wrapping and covers fit a terminal; written anywhere else, lines stay
	// whole and no picture escapes go out.
	cover := mode != coverNone && terminal
	// The path is long, so it gets the full width on a line of its own,
	// above the cover.
	full, width := 0, 0
	if terminal {
		cols, _, _, _ := winsize()
		full, width = cols-2, cols-2
		if cover {
			width -= coverCols + 2
		}
	}
	for _, l := range wrap(header, full, 0) {
		fmt.Fprintln(w, l)
	}
	var text []string
	for _, l := range lines {
		text = append(text, wrap(l.text, width, l.hang)...)
	}
	if !cover {
		for _, l := range text {
			fmt.Fprintln(w, l)
		}
		return
	}
	box := newCoverBox(cellSize())
	for len(text) < box.rows {
		text = append(text, "")
	}
	pad := strings.Repeat(" ", coverCols)
	left := make([]string, len(text))
	for i := range left {
		left[i] = pad
	}
	if img, err := decodeCover(r.Cover); err == nil {
		switch mode {
		case coverKitty:
			if esc, err := kittyCover(img, box); err == nil {
				left[0] = esc + pad
			}
		case coverITerm:
			if esc, err := itermCover(img, box); err == nil {
				left[0] = esc + pad
			}
		case coverBlocks:
			copy(left, blockCover(img, box))
		}
	}
	for i, l := range text {
		fmt.Fprintf(w, "%s  %s\n", left[i], l)
	}
}

// briefLabel is what the brief view calls each clean field.
var briefLabel = map[string]string{
	"title": "Name", "artist": "Artist", "album_artist": "Album Artist", "album": "Album",
	"grouping": "Grouping", "composer": "Composer", "work": "Work", "movement_name": "Movement",
	"movement": "Movement", "date": "Year", "track": "Track", "disc": "Disc", "bpm": "BPM",
	"key": "Key", "energy": "Energy", "comment": "Comments",
}

// mainTag is the tag that speaks for a file: its FLAC metadata or MP4 tags
// when they name a title, artist or album, else the first ID3v2 tag, else the
// first tag of any kind. tags is not empty.
func mainTag(tags []Tag) Tag {
	for _, t := range tags {
		if c := t.Clean; (t.Kind == "flac" || t.Kind == "mp4") && (c.Title != nil || c.Artist != nil || c.Album != nil) {
			return t
		}
	}
	for _, t := range tags {
		if t.Kind == "id3v2" {
			return t
		}
	}
	return tags[0]
}

// tagName is a tag's kind and version, as "ID3v2.4.0", "ID3v1.1", "APEv2", "FLAC" or "MP4".
func tagName(t Tag) string {
	switch t.Kind {
	case "unknown":
		return "unknown region"
	case "mp4":
		return "MP4"
	}
	return map[string]string{"id3v2": "ID3v", "id3v1": "ID3v", "id3v1-enhanced": "Enhanced ", "ape": "APEv", "lyrics3": "Lyrics3v", "flac": "FLAC", "mp4": "MP4"}[t.Kind] + t.Version
}

// line is one line of the brief view, and how far its wrapped continuations
// are indented.
type line struct {
	text string
	hang int
}

// sgr matches a color or style escape, which takes no room on screen.
var sgr = regexp.MustCompile(`\x1b\[[0-9;]*m`)

// wrap breaks s into lines of at most width visible characters, at the last
// space that fits or else mid-word, indenting continuations by hang. Escapes
// count as no width. A width of zero or less leaves s whole.
func wrap(s string, width, hang int) []string {
	if width <= 0 || visible(s) <= width {
		return []string{s}
	}
	var out []string
	var cur strings.Builder
	n, lastSpace, curWidth := 0, -1, width
	runes := []rune(s)
	for i := 0; i < len(runes); i++ {
		if runes[i] == 0x1b {
			if m := sgr.FindString(string(runes[i:])); m != "" {
				cur.WriteString(m)
				i += len([]rune(m)) - 1
				continue
			}
		}
		if n == curWidth {
			text := cur.String()
			rest := ""
			if lastSpace >= 0 {
				text, rest = text[:lastSpace], text[lastSpace+1:]
			}
			out = append(out, text)
			cur.Reset()
			cur.WriteString(strings.Repeat(" ", hang))
			cur.WriteString(rest)
			n, lastSpace, curWidth = hang+visible(rest), -1, width
		}
		if runes[i] == ' ' {
			lastSpace = cur.Len()
		}
		cur.WriteRune(runes[i])
		n++
	}
	return append(out, cur.String())
}

// visible is how many characters of s show on screen, escapes left out.
func visible(s string) int { return len([]rune(sgr.ReplaceAllString(s, ""))) }

// invalidNote says why a clean field's raw value was left out.
func invalidNote(field string) string {
	switch field {
	case "date":
		return "not a date"
	case "track", "disc":
		return "not a number"
	case "key":
		return "not a key"
	case "bpm":
		return "not a tempo"
	case "energy":
		return "not 1 to 10"
	}
	return "not valid"
}
