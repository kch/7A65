package main

import (
	"bytes"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"image"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// Fixtures are synthetic: made-up text, filler bytes for audio.

func ss(n int) []byte {
	return []byte{byte(n >> 21 & 0x7F), byte(n >> 14 & 0x7F), byte(n >> 7 & 0x7F), byte(n & 0x7F)}
}

func frame23(id string, body []byte) []byte {
	b := append([]byte(id), 0, 0, 0, 0, 0, 0)
	binary.BigEndian.PutUint32(b[4:8], uint32(len(body)))
	return append(b, body...)
}

func frame24(id string, body []byte) []byte {
	return append(append(append([]byte(id), ss(len(body))...), 0, 0), body...)
}

func text(s string) []byte { return append([]byte{0}, s...) }

func v23Tag(frames ...[]byte) []byte {
	body := bytes.Join(frames, nil)
	body = append(body, make([]byte, 16)...) // padding
	return append(append([]byte("ID3\x03\x00\x00"), ss(len(body))...), body...)
}

// v24Appended is an ID3v2.4 tag with a footer, as appended at a file's end.
func v24Appended(frames ...[]byte) []byte {
	body := bytes.Join(frames, nil)
	h := append([]byte("ID3\x04\x00\x10"), ss(len(body))...)
	f := append([]byte("3DI\x04\x00\x10"), ss(len(body))...)
	return append(append(h, body...), f...)
}

func apeFooter() []byte {
	b := make([]byte, 32)
	copy(b, "APETAGEX")
	binary.LittleEndian.PutUint32(b[8:], 2000)
	binary.LittleEndian.PutUint32(b[12:], 32)
	return b
}

func le32(n int) []byte { return binary.LittleEndian.AppendUint32(nil, uint32(n)) }

// apeItem is one APE item; flags 0 is text, 2 is binary.
func apeItem(key string, flags int, value string) []byte {
	b := append(le32(len(value)), le32(flags)...)
	return append(append(append(b, key...), 0), value...)
}

// apeTag is an APEv2 tag with a header and a footer.
func apeTag(items ...[]byte) []byte {
	body := bytes.Join(items, nil)
	block := func(flags int) []byte {
		b := append([]byte("APETAGEX"), le32(2000)...)
		b = append(append(append(b, le32(len(body)+32)...), le32(len(items))...), le32(flags)...)
		return append(b, make([]byte, 8)...)
	}
	return append(append(block(0xA0000000), body...), block(0x80000000)...)
}

func lyrics3v2(fields ...[2]string) []byte {
	b := "LYRICSBEGIN"
	for _, f := range fields {
		b += fmt.Sprintf("%s%05d%s", f[0], len(f[1]), f[1])
	}
	return []byte(fmt.Sprintf("%s%06dLYRICS200", b, len(b)))
}

func kinds(r FileResult) string {
	var k []string
	for _, t := range r.Tags {
		k = append(k, t.Kind+" "+t.Version)
	}
	return strings.Join(k, "|")
}

func TestAPEAndLyrics3(t *testing.T) {
	start := v23Tag(frame23("TIT2", text("Start Title")))
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x00}, 500)
	ape := apeTag(
		apeItem("Title", 0, "APE Title"),
		apeItem("Artist", 0, "One\x00Two"),
		apeItem("Track", 0, "5/8"),
		apeItem("MP3GAIN_MINMAX", 0, "001,002"),
		apeItem("Cover Art (Front)", 2, "a.png\x00\x01\x02"),
	)
	lyrics := lyrics3v2([2]string{"IND", "10"}, [2]string{"ETT", "Lyrics Title"}, [2]string{"LYR", "la\r\nla"})
	old := v1("V1 Title", 4, 17)
	path := writeFile(t, "a.mp3", start, audio, ape, lyrics, old)

	r := runJSON(t, path)[0]
	if got, want := kinds(r), "id3v2 2.3.0|ape 2|lyrics3 2|id3v1 1.1"; got != want {
		t.Fatalf("tags %s, want %s", got, want)
	}
	a, l := r.Tags[1], r.Tags[2]
	if c := a.Clean; str(c.Title) != "APE Title" || str(c.Artist) != "One; Two" || num(c.Track) != 5 || num(c.TrackTotal) != 8 || c.Pictures != 1 {
		t.Errorf("ape clean %+v", c)
	}
	if len(a.Frames) != 5 || len(a.Warnings) != 0 || a.Offset != int64(len(start)+len(audio)) {
		t.Errorf("ape tag %+v", a)
	}
	if str(l.Clean.Title) != "Lyrics Title" || !l.Clean.Lyrics || len(l.Warnings) != 0 || l.Offset != a.Offset+int64(len(ape)) {
		t.Errorf("lyrics tag %+v", l)
	}

	var out bytes.Buffer
	if code := run([]string{path}, &out, &out, true); code != 0 {
		t.Fatalf("exit %d: %s", code, out.String())
	}
	for _, want := range []string{"APEv2", "Lyrics3v2", "MP3GAIN_MINMAX", `la\r\nla`} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("text output lacks %s:\n%q", want, out.String())
		}
	}

	// Other orders: ID3v1 before the APE tag, Lyrics3v1, and an APE tag at
	// the start of the file.
	for want, parts := range map[string][][]byte{
		"id3v1 1.1|ape 2":             {audio, old, ape},
		"ape 2|lyrics3 1|id3v1 1.1":   {audio, ape, []byte("LYRICSBEGINla laLYRICSEND"), old},
		"lyrics3 2|ape 2":             {audio, lyrics, ape},
		"ape 2|id3v2 2.4.0|lyrics3 2": {audio, ape, v24Appended(frame24("TIT2", text("x"))), lyrics},
		"ape 2":                       {ape, audio},
		"id3v2 2.3.0|ape 2|id3v1 1.1": {start, ape, audio, old},
	} {
		if got := kinds(runJSON(t, writeFile(t, "o.mp3", parts...))[0]); got != want {
			t.Errorf("tags %s, want %s", got, want)
		}
	}
	// An APE tag 131 bytes long has "TAG", from its own magic, 128 from the end.
	short := apeTag(apeItem("Title", 0, strings.Repeat("x", 131-64-14)))
	if got := kinds(runJSON(t, writeFile(t, "s.mp3", audio, short))[0]); len(short) != 131 || got != "ape 2" {
		t.Errorf("%d-byte APE tag read as %s", len(short), got)
	}
	// Sizes that point outside the file.
	bad := apeTag(apeItem("Title", 0, "x"))
	binary.LittleEndian.PutUint32(bad[len(bad)-20:], 0xFFFFFFFF)
	res := runJSON(t, writeFile(t, "bad.mp3", audio, bad), writeFile(t, "badl.mp3", []byte("LYRICSBEGIN999999LYRICS200")), writeFile(t, "cut.mp3", ape[:40]))
	if !slices.ContainsFunc(res[0].Notes, func(n string) bool { return strings.Contains(n, "impossible size") }) {
		t.Errorf("an APE size past the file gave notes %q", res[0].Notes)
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

func enhanced(title string) []byte {
	b := make([]byte, 227)
	copy(b, "TAG+")
	copy(b[4:], title)
	b[184] = 3
	copy(b[185:], "Lounge")
	return b
}

func v1(title string, track byte, genre byte) []byte {
	b := make([]byte, 128)
	copy(b, "TAG")
	copy(b[3:], title)
	copy(b[33:], "Placeholder Band")
	copy(b[93:], "2004")
	b[126], b[127] = track, genre
	return b
}

func writeFile(t *testing.T, name string, parts ...[]byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, bytes.Join(parts, nil), 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func runJSON(t *testing.T, paths ...string) []FileResult {
	t.Helper()
	var out, errb bytes.Buffer
	if code := run(append([]string{"--json"}, paths...), &out, &errb, true); code != 0 {
		t.Fatalf("exit %d: %s", code, errb.String())
	}
	var rs []FileResult
	dec := json.NewDecoder(&out)
	for dec.More() {
		var r FileResult
		if err := dec.Decode(&r); err != nil {
			t.Fatal(err)
		}
		rs = append(rs, r)
	}
	return rs
}

func TestEveryTagInOneFile(t *testing.T) {
	start := v23Tag(
		frame23("TIT2", text("Start Title")),
		frame23("TRCK", text("2/9")),
		frame23("TCON", text("(31)")),
		frame23("APIC", append(append([]byte{0}, "image/jpeg\x00\x03cover\x00"...), make([]byte, 2048)...)),
	)
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x00}, 500)
	appended := v24Appended(frame24("TIT2", text("Appended Title")), frame24("TDRC", text("2010-05-06")))
	path := writeFile(t, "all.mp3", start, audio, appended, apeFooter(), enhanced("Enhanced Title"), v1("V1 Title", 4, 17))

	rs := runJSON(t, path)
	if len(rs) != 1 {
		t.Fatalf("got %d results", len(rs))
	}
	r := rs[0]
	var kinds []string
	for _, tag := range r.Tags {
		kinds = append(kinds, tag.Kind+" "+tag.Version)
	}
	want := []string{"id3v2 2.3.0", "id3v2 2.4.0", "ape 2", "id3v1-enhanced TAG+", "id3v1 1.1"}
	if strings.Join(kinds, "|") != strings.Join(want, "|") {
		t.Fatalf("tags %q, want %q", kinds, want)
	}
	if got := str(r.Tags[0].Clean.Title); got != "Start Title" {
		t.Errorf("start title %q", got)
	}
	if c := r.Tags[0].Clean; num(c.Track) != 2 || num(c.TrackTotal) != 9 || strings.Join(c.Genres, ",") != "Trance" {
		t.Errorf("start clean %+v", c)
	}
	if got := num(r.Tags[0].Frames[3].DataSize); got != 2048 {
		t.Errorf("picture size %d", got)
	}
	if got := str(r.Tags[1].Clean.Date); got != "2010-05-06" {
		t.Errorf("appended date %q", got)
	}
	if want := int64(len(start) + len(audio)); r.Tags[1].Offset != want {
		t.Errorf("appended offset %d, want %d", r.Tags[1].Offset, want)
	}
	if c := r.Tags[4].Clean; str(c.Title) != "V1 Title" || num(c.Track) != 4 || strings.Join(c.Genres, ",") != "Rock" {
		t.Errorf("v1 clean %+v", c)
	}
	if len(r.Notes) != 0 {
		t.Errorf("notes %q", r.Notes)
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

func TestJSONKeepsParserFields(t *testing.T) {
	path := writeFile(t, "c.mp3", v23Tag(frame23("COMM", []byte("\x00eng\x00plain words"))))
	var out bytes.Buffer
	run([]string{"--json", path}, &out, &out, false)
	line := out.String()
	for _, want := range []string{`"offset":0,"kind":"id3v2"`, `"desc":""`, `"text":"plain words"`} {
		if !strings.Contains(line, want) {
			t.Errorf("JSON lacks %s:\n%s", want, line)
		}
	}
}

// Text values are objects: a plain value holds its text, a repaired one also
// the declared reading, the stored bytes in hex and the fix. Frames of text
// name the encoding their format declares.
func TestTextValueJSON(t *testing.T) {
	// "BrÃ¼xsel": UTF-8 encoded twice, in a UTF-8 (encoding 3) text frame.
	double := append([]byte{3}, "Br\xc3\x83\xc2\xbcxsel"...)
	path := writeFile(t, "v.mp3", v24Appended(frame24("TIT2", text("Jardin")), frame24("TPE1", double)), v1("V1 Title", 4, 17))
	var out bytes.Buffer
	run([]string{"--json", path}, &out, &out, false)
	line := out.String()
	for _, want := range []string{
		`"type":"text","encoding":"latin-1","values":[{"text":"Jardin"}]`,
		`"type":"text","encoding":"utf-8","values":[{"text":"Brüxsel","stored":"BrÃ¼xsel","bytes":"4272c383c2bc7873656c","fix":"double-encoded-utf8"}]`,
		`"id":"title","offset":3,"size":0,"flags":[],"warnings":[],"type":"field","encoding":"latin-1","values":[{"text":"V1 Title"}]`,
		`"id":"track","offset":126,"size":0,"flags":[],"warnings":[],"type":"field","values":[{"text":"4"}]`,
	} {
		if !strings.Contains(line, want) {
			t.Errorf("JSON lacks %s:\n%s", want, line)
		}
	}
	f := runJSON(t, path)[0].Tags[0].Frames[1]
	want := TextValue{Text: "Brüxsel", Stored: "BrÃ¼xsel", Bytes: "4272c383c2bc7873656c", Fix: "double-encoded-utf8"}
	if f.Encoding != "utf-8" || len(f.Values) != 1 || f.Values[0] != want {
		t.Errorf("decoded frame: %+v", f)
	}
}

func TestTextOutput(t *testing.T) {
	path := writeFile(t, "t.mp3", v23Tag(
		frame23("TIT2", text("Plain \x1b[31mTitle")),
		frame23("TPE1", text("Placeholder Band")),
		frame23("POPM", []byte("x@example.org\x00\xC4\x00\x02")),
	))
	var out bytes.Buffer
	if code := run([]string{path}, &out, &out, true); code != 0 {
		t.Fatalf("exit %d: %s", code, out.String())
	}
	s := out.String()
	if !strings.Contains(s, "\x1b[36mID3v2.3.0") {
		t.Errorf("no colored tag header:\n%s", s)
	}
	if strings.Contains(s, "\x1b[31mTitle") || !strings.Contains(s, `Plain \x1b[31mTitle`) {
		t.Errorf("control characters from the tag reached the terminal:\n%q", s)
	}
	if !strings.Contains(s, "★★★★☆ (196)") {
		t.Errorf("no rating:\n%s", s)
	}
}

func TestDamagedAndMissing(t *testing.T) {
	cut := v23Tag(frame23("TIT2", text("Cut")))
	binary.BigEndian.PutUint32(cut[14:18], 5000) // frame bigger than the tag
	paths := []string{
		writeFile(t, "cut.mp3", cut),
		writeFile(t, "none.mp3", bytes.Repeat([]byte{1}, 300)),
		writeFile(t, "tiny.mp3", []byte("ID3")),
		writeFile(t, "huge-size.mp3", []byte("ID3\x03\x00\x00\x7F\x7F\x7F\x7FTIT2")),
	}
	rs := runJSON(t, paths...)
	if len(rs[0].Tags) != 1 || len(rs[0].Tags[0].Frames[0].Warnings) == 0 {
		t.Errorf("cut tag: %+v", rs[0].Tags)
	}
	if len(rs[1].Tags) != 0 || len(rs[2].Tags) != 0 {
		t.Errorf("untagged files gave tags: %+v %+v", rs[1].Tags, rs[2].Tags)
	}
	if len(rs[3].Tags) != 1 || len(rs[3].Notes) == 0 {
		t.Errorf("oversized tag: %+v notes %q", rs[3].Tags, rs[3].Notes)
	}
}

func TestUsage(t *testing.T) {
	var out, errb bytes.Buffer
	if code := run([]string{"-h"}, &out, &errb, false); code != 0 || !strings.Contains(out.String(), "usage: tags") {
		t.Errorf("-h: %d %q", code, out.String())
	}
	if code := run(nil, &out, &errb, false); code != exitUsage {
		t.Errorf("no files: exit %d", code)
	}
	if code := run([]string{filepath.Join(t.TempDir(), "missing.mp3")}, &out, &errb, false); code != exitNoInput {
		t.Errorf("missing file: exit %d", code)
	}
}

func mp4Box(kind string, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	h := make([]byte, 8)
	binary.BigEndian.PutUint32(h, uint32(len(b)+8))
	copy(h[4:], kind)
	return append(h, b...)
}

func mp4Data(code byte, value []byte) []byte {
	return mp4Box("data", []byte{0, 0, 0, code, 0, 0, 0, 0}, value)
}

// mp4Moov is a moov box with iTunes tags: udta/meta/ilst with these items.
func mp4Moov(items ...[]byte) []byte {
	meta := mp4Box("meta", make([]byte, 4), mp4Box("hdlr", make([]byte, 25)), mp4Box("ilst", items...))
	return mp4Box("moov", mp4Box("mvhd", make([]byte, 100)), mp4Box("udta", meta))
}

var (
	mp4Ftyp  = mp4Box("ftyp", []byte("M4A \x00\x00\x00\x00M4A mp42isom"))
	mp4Mdat  = mp4Box("mdat", bytes.Repeat([]byte{0x21, 0x10}, 300))
	mp4Cover = append([]byte{0xFF, 0xD8, 0xFF, 0xE0}, make([]byte, 60)...)
	mp4Items = [][]byte{
		mp4Box("\xa9nam", mp4Data(1, []byte("Box Title"))),
		mp4Box("\xa9ART", mp4Data(1, []byte("Placeholder Band"))),
		mp4Box("trkn", mp4Data(0, []byte{0, 0, 0, 4, 0, 10, 0, 0})),
		mp4Box("gnre", mp4Data(0, []byte{0, 18})),
		mp4Box("covr", mp4Data(13, mp4Cover)),
		mp4Box("NITR"),
	}
)

func TestMP4(t *testing.T) {
	moov := mp4Moov(mp4Items...)
	paths := []string{
		writeFile(t, "a.m4a", mp4Ftyp, moov, mp4Mdat),
		// moov after mdat, an ID3v2 tag glued on the front, ID3v1 at the end
		writeFile(t, "b.m4a", v23Tag(frame23("TIT2", text("Glued"))), mp4Ftyp, mp4Mdat, moov, v1("End Title", 1, 17)),
		// mdat whose last 128 bytes look like an ID3v1 tag
		writeFile(t, "c.m4a", mp4Ftyp, moov, mp4Box("mdat", v1("Not A Tag", 1, 17))),
		// an ID3v2.4 tag appended after the boxes
		writeFile(t, "e.m4a", mp4Ftyp, moov, mp4Mdat, v24Appended(frame24("TIT2", text("Appended")))),
		// a box whose size runs past the end of the file
		writeFile(t, "d.m4a", mp4Ftyp, moov, mp4Box("mdat", make([]byte, 40))[:30]),
	}
	rs := runJSON(t, paths...)
	kinds := func(r FileResult) string {
		var ks []string
		for _, tag := range r.Tags {
			ks = append(ks, tag.Kind)
		}
		return strings.Join(ks, " ")
	}
	a := rs[0]
	if kinds(a) != "mp4" || a.Tags[0].Offset != int64(len(mp4Ftyp)) || len(a.Notes) != 0 {
		t.Fatalf("a.m4a: tags %q, notes %q", kinds(a), a.Notes)
	}
	c := a.Tags[0].Clean
	if str(c.Title) != "Box Title" || str(c.Artist) != "Placeholder Band" || num(c.Track) != 4 || num(c.TrackTotal) != 10 ||
		strings.Join(c.Genres, ",") != "Rock" || c.Pictures != 1 {
		t.Errorf("a.m4a clean %+v", c)
	}
	f := a.Tags[0].Frames
	if len(f) != 6 || f[4].Type != "picture" || f[4].Mime != "image/jpeg" || num(f[4].DataSize) != uint64(len(mp4Cover)) {
		t.Errorf("a.m4a frames %+v", f)
	}
	if len(f) == 6 && (f[5].ID != "NITR" || len(f[5].Warnings) != 1) {
		t.Errorf("empty item %+v", f[5])
	}
	if kinds(rs[1]) != "id3v2 mp4 id3v1" || str(rs[1].Tags[1].Clean.Title) != "Box Title" || str(rs[1].Tags[2].Clean.Title) != "End Title" {
		t.Errorf("b.m4a: tags %q", kinds(rs[1]))
	}
	if kinds(rs[2]) != "mp4" {
		t.Errorf("c.m4a: tags %q, want the ID3v1 look-alike inside mdat left alone", kinds(rs[2]))
	}
	if kinds(rs[3]) != "mp4 id3v2" || len(rs[3].Notes) != 0 {
		t.Errorf("e.m4a: tags %q, notes %q", kinds(rs[3]), rs[3].Notes)
	}
	if kinds(rs[4]) != "mp4" || len(rs[4].Notes) != 1 || !strings.Contains(rs[4].Notes[0], "broken size") {
		t.Errorf("d.m4a: tags %q, notes %q", kinds(rs[4]), rs[4].Notes)
	}

	if r := readFileWith(paths[0], true, false); !bytes.Equal(r.Cover, mp4Cover) {
		t.Errorf("cover %d bytes, want %d", len(r.Cover), len(mp4Cover))
	}
	var out bytes.Buffer
	run([]string{"--color", "--brief", paths[1]}, &out, &out, false)
	if s := out.String(); !strings.Contains(s, "Box Title") || !strings.Contains(s, "ID3v2.3.0, MP4, ID3v1.1") {
		t.Errorf("brief view:\n%s", s)
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

// An APE tag with items and a footer but no header reads as APE.
func TestAPEFooterOnly(t *testing.T) {
	items := apeItem("Title", 0, "Footer Only")
	footer := append([]byte("APETAGEX"), le32(2000)...)
	footer = append(footer, le32(len(items)+32)...)
	footer = append(footer, le32(1)...)
	footer = append(footer, le32(0)...)
	footer = append(footer, make([]byte, 8)...)
	r := runJSON(t, writeFile(t, "f.mp3", []byte{0xFF, 0xFB, 0x90, 0}, items, footer))[0]
	if got := kinds(r); got != "ape 2" {
		t.Fatalf("footer-only APE read as %q", got)
	}
	if title := r.Tags[0].Clean.Title; title == nil || *title != "Footer Only" {
		t.Errorf("title %v", title)
	}
}

// A date that isn't one is left out and named in both views.
func TestInvalidDateShown(t *testing.T) {
	path := writeFile(t, "d.mp3", v23Tag(frame23("TYER", text("2006 / 2016"))), []byte{0xFF, 0xFB, 0x90, 0})
	r := runJSON(t, path)[0]
	c := r.Tags[0].Clean
	if c.Date != nil || len(c.Invalid) != 1 || c.Invalid[0].Raw != "2006 / 2016" {
		t.Fatalf("clean %+v", c)
	}
	var full, brief strings.Builder
	render(&full, r, false)
	renderBrief(&brief, r, false, coverNone, false)
	for name, out := range map[string]string{"full": full.String(), "brief": brief.String()} {
		if !strings.Contains(out, "2006 / 2016 (not a date)") {
			t.Errorf("%s view:\n%s", name, out)
		}
	}
}

// Wrapping keeps lines within the width, breaks at spaces, ignores color
// escapes in the count, and indents continuations.
func TestWrap(t *testing.T) {
	lines := wrap("\x1b[2mName\x1b[0m one two three four", 12, 2)
	for _, l := range lines {
		if visible(l) > 12 {
			t.Errorf("line %q is %d wide", l, visible(l))
		}
	}
	if len(lines) < 2 || !strings.HasPrefix(lines[1], "  ") {
		t.Errorf("lines %q", lines)
	}
	if got := wrap("short", 0, 2); len(got) != 1 {
		t.Errorf("width 0 wrapped: %q", got)
	}
}

// The cover box is square on screen and the picture keeps its shape.
func TestCoverBox(t *testing.T) {
	box := newCoverBox(13, 32)
	if box.cols != coverCols || box.rows != 8 || box.w != 260 || box.h != 256 {
		t.Errorf("box %+v", box)
	}
	wide := image.NewNRGBA(image.Rect(0, 0, 40, 10))
	for i := range wide.Pix {
		wide.Pix[i] = 255
	}
	out := fitted(wide, 40, 40)
	if out.NRGBAAt(20, 0).A != 0 || out.NRGBAAt(20, 20).A == 0 {
		t.Error("a wide picture should be centered with transparent rows above and below")
	}
	lines := blockCover(wide, newCoverBox(8, 16))
	if len(lines) != 10 || !strings.Contains(strings.Join(lines, ""), "▀") {
		t.Errorf("half-block cover: %d lines", len(lines))
	}
}

// A file list on stdin: newline-separated, or NUL-separated when it holds a
// NUL; output keeps the list's order whatever the number of workers.
func TestStdinList(t *testing.T) {
	var paths []string
	for i := range 12 {
		paths = append(paths, writeFile(t, fmt.Sprintf("f%d.mp3", i), v23Tag(frame23("TIT2", text(fmt.Sprintf("Track %d", i)))), []byte{0xFF, 0xFB, 0x90, 0}))
	}
	for _, sep := range []string{"\n", "\x00"} {
		var out, errs bytes.Buffer
		in := strings.NewReader(strings.Join(paths, sep) + sep)
		if code := runWith([]string{"--json", "-j", "4"}, in, &out, &errs, false); code != 0 {
			t.Fatalf("exit %d: %s", code, errs.String())
		}
		lines := strings.Split(strings.TrimSpace(out.String()), "\n")
		if len(lines) != len(paths) {
			t.Fatalf("%d results for %d paths", len(lines), len(paths))
		}
		for i, l := range lines {
			var r FileResult
			if err := json.Unmarshal([]byte(l), &r); err != nil || r.Path != paths[i] {
				t.Errorf("result %d is %q, want %q (%v)", i, r.Path, paths[i], err)
			}
		}
	}
	if got := pathList([]byte("a\r\nb\n\n"), false); !slices.Equal(got, []string{"a", "b"}) {
		t.Errorf("pathList: %q", got)
	}
	// An empty list, as from a search that matched nothing, prints nothing.
	for _, args := range [][]string{{"--json"}, {"--text"}, {"--check"}} {
		var out, errs bytes.Buffer
		if code := runWith(args, strings.NewReader(""), &out, &errs, false); code != 0 || out.Len() != 0 || errs.Len() != 0 {
			t.Errorf("%v with an empty list: exit %d, stdout %q, stderr %q", args, code, out.String(), errs.String())
		}
	}
}

// Tags the reader finds past the obvious places: a stacked tag after a gap,
// an ID3v2.3 tag appended at the end with no footer, and, with --deep, a tag
// in the middle of a joined file.
func TestTagsOffTheUsualPlaces(t *testing.T) {
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0}, 2048)
	first := v23Tag(frame23("TIT2", text("First")))
	second := v23Tag(frame23("TIT2", text("After Gap")))
	gap := []byte{0x13, 0x87, 0xDA, 0x42}
	r := runJSON(t, writeFile(t, "gap.mp3", first, gap, second, audio))[0]
	if got := kinds(r); got != "id3v2 2.3.0|id3v2 2.3.0" {
		t.Errorf("gap: tags %s, notes %q", got, r.Notes)
	}
	appended := v23Tag(frame23("TIT2", text("Appended")))
	r = runJSON(t, writeFile(t, "end.mp3", audio, appended))[0]
	if got := kinds(r); got != "id3v2 2.3.0" || r.Tags[0].Offset != int64(len(audio)) {
		t.Errorf("appended: tags %s at %v", got, r.Tags)
	}
	middle := v23Tag(frame23("TIT2", text("Second Song")))
	path := writeFile(t, "joined.mp3", first, audio, middle, audio)
	if got := kinds(readFileWith(path, false, false)); got != "id3v2 2.3.0" {
		t.Errorf("without --deep: %s", got)
	}
	deep := readFileWith(path, false, true)
	if got := kinds(deep); got != "id3v2 2.3.0|id3v2 2.3.0" || len(deep.Notes) == 0 {
		t.Errorf("with --deep: %s, notes %q", got, deep.Notes)
	}
}

// --check prints nothing for a good file and one line for a bad one, and
// exits 65 when it found problems.
func TestCheck(t *testing.T) {
	good := writeFile(t, "good.mp3", v23Tag(frame23("TIT2", text("Fine"))), []byte{0xFF, 0xFB, 0x90, 0})
	bad := writeFile(t, "bad.mp3", v23Tag(frame23("TYER", text("2006 / 2016"))), []byte{0xFF, 0xFB, 0x90, 0})
	var out, errs bytes.Buffer
	if code := run([]string{"--check", good}, &out, &errs, false); code != 0 || out.Len() != 0 {
		t.Errorf("good file: exit %d, output %q", code, out.String())
	}
	out.Reset()
	code := run([]string{"--check", good, bad}, &out, &errs, false)
	if code != exitDataErr || strings.Count(out.String(), "\n") != 1 || !strings.HasPrefix(out.String(), bad+": ") || !strings.Contains(out.String(), "2006 / 2016") {
		t.Errorf("bad file: exit %d, output %q", code, out.String())
	}
	out.Reset()
	if code := run([]string{"--check", filepath.Join(t.TempDir(), "gone.mp3")}, &out, &errs, false); code != exitNoInput || out.Len() == 0 {
		t.Errorf("missing file: exit %d, output %q", code, out.String())
	}
}

// Pictures go only where the terminal can show them.
func TestCoverModeFor(t *testing.T) {
	env := func(kv ...string) func(string) string {
		m := map[string]string{}
		for i := 0; i+1 < len(kv); i += 2 {
			m[kv[i]] = kv[i+1]
		}
		return func(k string) string { return m[k] }
	}
	cases := []struct {
		env  func(string) string
		want coverMode
	}{
		{env("TERM_PROGRAM", "Apple_Terminal", "COLORTERM", "truecolor"), coverNone},
		{env("TERM_PROGRAM", "iTerm.app"), coverITerm},
		{env("TERM_PROGRAM", "rex"), coverKitty},
		{env("TERM", "xterm-kitty"), coverKitty},
		{env("TMUX", "/tmp/tmux", "TERM_PROGRAM", "rex"), coverNone},
		{env("TMUX", "/tmp/tmux", "COLORTERM", "truecolor"), coverBlocks},
		{env("COLORTERM", "24bit"), coverBlocks},
		{env("TERM", "xterm-256color"), coverNone},
	}
	for i, c := range cases {
		if got := coverModeFor(c.env); got != c.want {
			t.Errorf("case %d: %d, want %d", i, got, c.want)
		}
	}
}

// --cover on a terminal that can't show pictures prints the fields without
// one and says so on stderr.
func TestCoverSkippedWhereUnsupported(t *testing.T) {
	t.Setenv("TERM_PROGRAM", "Apple_Terminal")
	path := writeFile(t, "a.mp3", v23Tag(frame23("TIT2", text("Art"))), []byte{0xFF, 0xFB, 0x90, 0})
	var out, errs bytes.Buffer
	if code := run([]string{"--brief", "--cover", path}, &out, &errs, true); code != 0 {
		t.Fatalf("exit %d", code)
	}
	if !strings.Contains(errs.String(), "can't show pictures") || strings.Contains(out.String(), "\x1b_G") || strings.Contains(out.String(), "▀") {
		t.Errorf("stderr %q, stdout %q", errs.String(), out.String())
	}
}

// Skipping picture data changes nothing in the output but the bytes read:
// the same frames, the same picture sizes, for each ID3v2 version.
func TestSparsePictures(t *testing.T) {
	big := bytes.Repeat([]byte{0xAB}, 50000)
	apic := append(append([]byte{0}, "image/jpeg\x00\x03front\x00"...), big...)
	pic := append(append([]byte{0}, "JPG\x03front\x00"...), big...)
	v22 := func(frames ...[]byte) []byte {
		body := bytes.Join(frames, nil)
		return append(append([]byte("ID3\x02\x00\x00"), ss(len(body))...), body...)
	}
	f22 := func(id string, b []byte) []byte {
		return append(append([]byte(id), byte(len(b)>>16), byte(len(b)>>8), byte(len(b))), b...)
	}
	cases := map[string][]byte{
		"v2.2": v22(f22("TT2", text("Two")), f22("PIC", pic)),
		"v2.3": v23Tag(frame23("TIT2", text("Three")), frame23("APIC", apic)),
		"v2.4": v24Appended(frame24("TIT2", text("Four")), frame24("APIC", apic)),
	}
	for name, tag := range cases {
		path := writeFile(t, name+".mp3", tag, []byte{0xFF, 0xFB, 0x90, 0})
		full, _ := json.Marshal(readFileWith(path, true, false).Tags)
		sparse, _ := json.Marshal(readFileWith(path, false, false).Tags)
		if !bytes.Equal(full, sparse) {
			t.Errorf("%s: sparse read differs:\n%s\n%s", name, full, sparse)
		}
	}
}

// Picture data past the first kilobyte stays unread in every ID3v2 version,
// including ID3v2.4 frames whose syncsafe and plain sizes differ.
func TestSparseSkipsPictureData(t *testing.T) {
	// Image data that ends the way a JPEG does, so the frame ends with its image.
	big := append(bytes.Repeat([]byte{0xAB}, 49998), 0xFF, 0xD9)
	apic := append(append([]byte{0}, "image/jpeg\x00\x03front\x00"...), big...)
	for name, tag := range map[string][]byte{
		"v2.3": v23Tag(frame23("TIT2", text("Three")), frame23("APIC", apic)),
		"v2.4": v24Appended(frame24("TIT2", text("Four")), frame24("APIC", apic)),
	} {
		at := func(o, n int64) ([]byte, error) { return tag[o : o+n], nil }
		got, err := sparseID3(at, 0, int64(len(tag)))
		if err != nil {
			t.Fatal(err)
		}
		if read := len(got) - bytes.Count(got, []byte{0}); read > 4096 {
			t.Errorf("%s: %d nonzero bytes read, want the picture skipped", name, read)
		}
	}
}

// --text gives the human view without color anywhere, NO_COLOR takes color
// off a terminal's view, and --color puts it back.
func TestColorChoice(t *testing.T) {
	path := writeFile(t, "c.mp3", v23Tag(frame23("TIT2", text("Plain"))), []byte{0xFF, 0xFB, 0x90, 0})
	run := func(terminal bool, args ...string) string {
		var out, errs bytes.Buffer
		if code := runWith(append(args, path), nil, &out, &errs, terminal); code != 0 {
			t.Fatalf("%v: exit %d: %s", args, code, errs.String())
		}
		return out.String()
	}
	colored := func(s string) bool { return strings.Contains(s, "\x1b[") }
	cases := []struct {
		name     string
		noColor  string
		terminal bool
		args     []string
		text     bool
		color    bool
	}{
		{"--text piped", "", false, []string{"--text"}, true, false},
		{"--text --brief piped", "", false, []string{"--text", "--brief"}, true, false},
		{"--text on a terminal", "", true, []string{"--text"}, true, false},
		{"terminal", "", true, nil, true, true},
		{"terminal with NO_COLOR", "1", true, nil, true, false},
		{"--color with NO_COLOR", "1", false, []string{"--color"}, true, true},
		{"piped", "", false, nil, false, false},
	}
	for _, c := range cases {
		t.Setenv("NO_COLOR", c.noColor)
		out := run(c.terminal, c.args...)
		if isText := !strings.HasPrefix(out, "{"); isText != c.text {
			t.Errorf("%s: text %v, want %v", c.name, isText, c.text)
		}
		if colored(out) != c.color {
			t.Errorf("%s: color %v, want %v:\n%s", c.name, colored(out), c.color, out)
		}
		if c.text && !strings.Contains(out, "Plain") {
			t.Errorf("%s: title missing:\n%s", c.name, out)
		}
	}
}

// The brief view lists repaired fields after every other field.
func TestRepairedLast(t *testing.T) {
	// "BrÃ¼xsel": UTF-8 encoded twice, in a UTF-8 (encoding 3) text frame.
	double := append([]byte{3}, "Br\xc3\x83\xc2\xbcxsel"...)
	path := writeFile(t, "r.mp3", v24Appended(frame24("TIT2", text("Jardin")), frame24("TPE1", double), frame24("TCON", text("House"))), []byte{0xFF, 0xFB, 0x90, 0})
	var out, errs bytes.Buffer
	if code := runWith([]string{"--text", "--brief", path}, nil, &out, &errs, false); code != 0 {
		t.Fatalf("exit %d: %s", code, errs.String())
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if len(lines) < 2 || !strings.HasPrefix(lines[len(lines)-2], "Repaired") {
		t.Errorf("Repaired not the last field:\n%s", out.String())
	}
}

// A compressed frame is a note, not a problem: plain --check stays quiet with
// exit 0, --notes lists it, and the JSON carries the zlib stream and declared
// size, which a consumer can inflate back to the frame.
func TestCompressedFrame(t *testing.T) {
	plain := text("Inflated title")
	var z bytes.Buffer
	w := zlib.NewWriter(&z)
	w.Write(plain)
	w.Close()
	body := append([]byte{0, 0, 0, byte(len(plain))}, z.Bytes()...)
	frame := append([]byte("TIT2"), 0, 0, 0, byte(len(body)), 0, 0x80)
	frame = append(frame, body...)
	path := writeFile(t, "z.mp3", v23Tag(frame), []byte{0xFF, 0xFB, 0x90, 0})
	check := func(args ...string) (string, int) {
		var out, errs bytes.Buffer
		code := runWith(append(args, path), nil, &out, &errs, false)
		return out.String(), code
	}
	if out, code := check("--check"); out != "" || code != 0 {
		t.Errorf("--check: exit %d, output %q", code, out)
	}
	if out, code := check("--check", "--notes"); !strings.Contains(out, "note: ID3v2.3.0 TIT2: compressed, not decoded") || code != 0 {
		t.Errorf("--check --notes: exit %d, output %q", code, out)
	}
	f := runJSON(t, path)[0].Tags[0].Frames[0]
	if f.Type != "compressed" || f.DecompressedSize == nil || *f.DecompressedSize != uint64(len(plain)) {
		t.Fatalf("frame: %+v", f)
	}
	stream, err := base64.StdEncoding.DecodeString(f.DataBase64)
	if err != nil {
		t.Fatal(err)
	}
	r, err := zlib.NewReader(bytes.NewReader(stream))
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := io.ReadAll(r); !bytes.Equal(got, plain) {
		t.Errorf("inflated %q, want %q", got, plain)
	}
}

// trmd is one chunk of Traktor's analysis, its ID stored with the bytes
// reversed, holding either kids or a payload.
func trmd(id string, payload []byte, kids ...[]byte) []byte {
	if len(kids) > 0 {
		payload = bytes.Join(kids, nil)
	}
	b := []byte{id[3], id[2], id[1], id[0]}
	b = binary.LittleEndian.AppendUint32(b, uint32(len(payload)))
	b = binary.LittleEndian.AppendUint32(b, uint32(len(kids)))
	return append(b, payload...)
}

// trmdCue is one cue as CUEP stores it, with an ASCII name.
func trmdCue(name string, kind int32, start, length float64, hotcue int32) []byte {
	b := le32(1)
	b = append(b, le32(len(name))...)
	for _, r := range name {
		b = binary.LittleEndian.AppendUint16(b, uint16(r))
	}
	b = append(b, le32(0)...)
	b = binary.LittleEndian.AppendUint32(b, uint32(kind))
	b = binary.LittleEndian.AppendUint64(b, math.Float64bits(start))
	b = binary.LittleEndian.AppendUint64(b, math.Float64bits(length))
	b = append(b, le32(-1)...)
	return binary.LittleEndian.AppendUint32(b, uint32(hotcue))
}

// traktorData is a TRAKTOR4 frame's data: version 7, analyzed 2016-03-02,
// 126 BPM in A minor, a grid marker, four cue points and a loop.
func traktorData() []byte {
	cues := [][]byte{
		trmdCue("AutoGrid", 4, 12.5, 0, 0),
		trmdCue("Intro", 0, 1000, 0, 1),
		trmdCue("n.n.", 0, 30000, 0, -1),
		trmdCue("Out", 2, 300000, 0, -1),
		trmdCue("", 3, 0, 0, -1),
		trmdCue("Drop", 5, 61000.25, 1904.7619, 2),
	}
	cuep := append(le32(len(cues)), bytes.Join(cues, nil)...)
	f32 := func(x float32) []byte { return binary.LittleEndian.AppendUint32(nil, math.Float32bits(x)) }
	return trmd("TRMD", nil,
		trmd(" HDR", nil, trmd("FMOD", []byte{2, 3, 0xE0, 0x07}), trmd("VRSN", le32(7))),
		trmd("DATA", nil, trmd("HBPM", f32(126)), trmd("BPMQ", f32(1)), trmd("MKEY", le32(21)), trmd("CUEP", cuep)),
	)
}

func traktorFrame(data []byte) []byte {
	return frame24("PRIV", append([]byte("TRAKTOR4\x00"), data...))
}

// A TRAKTOR4 frame is decoded: one line in the brief view, the analysis in
// the clean record and on the frame in the JSON. Data that can't be read
// leaves the frame as stored, with a warning --check reports.
func TestTraktor(t *testing.T) {
	data := traktorData()
	path := writeFile(t, "dj.mp3", v24Appended(frame24("TIT2", text("Set Opener")), traktorFrame(data)), []byte{0xFF, 0xFB, 0x90, 0})
	var out, errs bytes.Buffer
	if code := runWith([]string{"--text", "--brief", path}, nil, &out, &errs, false); code != 0 {
		t.Fatalf("exit %d: %s", code, errs.String())
	}
	if want := "\nTraktor       126.00 BPM · Am · 4 cues, 1 loop · analyzed 2016-03-02\n"; !strings.Contains(out.String(), want) {
		t.Errorf("brief lacks %q:\n%s", want, out.String())
	}
	if strings.Contains(out.String(), "DJ data") {
		t.Errorf("brief names Traktor twice:\n%s", out.String())
	}

	out.Reset()
	run([]string{"--json", path}, &out, &out, false)
	analysis := `{"version":7,"analyzed":"2016-03-02","bpm":126,"bpm_quality":100,"key":"Am","camelot":"8A",` +
		`"cues":[{"name":"Intro","kind":"cue","start_ms":1000,"hotcue":1},{"name":"n.n.","kind":"cue","start_ms":30000},{"name":"Out","kind":"fade-out","start_ms":300000},{"name":"","kind":"load","start_ms":0}],` +
		`"loops":[{"name":"Drop","start_ms":61000.25,"length_ms":1904.7619,"hotcue":2}],` +
		`"grid":[{"name":"AutoGrid","start_ms":12.5,"hotcue":0}]}`
	for _, want := range []string{
		`"dj_data":["Traktor"],"traktor":` + analysis,
		fmt.Sprintf(`"type":"traktor","owner":"TRAKTOR4","data_size":%d,"traktor":%s}`, len(data), analysis),
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("JSON lacks %s:\n%s", want, out.String())
		}
	}
	tag := runJSON(t, path)[0].Tags[0]
	if a := tag.Clean.Traktor; a == nil || *a.BPM != 126 || *a.Key != "Am" || len(a.Cues) != 4 || len(a.Loops) != 1 || len(a.Grid) != 1 || *a.Loops[0].HotCue != 2 {
		t.Errorf("clean traktor %+v", a)
	}

	out.Reset()
	run([]string{"--text", path}, &out, &out, false)
	for _, want := range []string{
		"PRIV  TRAKTOR4, " + bytesText(uint64(len(data))) + ": version 7 · 126 BPM (quality 100%) · Am (8A) · 4 cues, 1 loop, 1 grid marker · analyzed 2016-03-02\n",
		"load      0:00.000\n",
		"grid      0:00.013  \"AutoGrid\"  hot cue 1\n",
		"loop      1:01.000 for 1.905 s  \"Drop\"  hot cue 3\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("full view lacks %q:\n%s", want, out.String())
		}
	}

	broken := writeFile(t, "broken.mp3", v24Appended(traktorFrame(data[:len(data)-1])), []byte{0xFF, 0xFB, 0x90, 0})
	out.Reset()
	if code := runWith([]string{"--check", broken}, nil, &out, &errs, false); code != exitDataErr || !strings.Contains(out.String(), "ID3v2.4.0 PRIV: Traktor data could not be read: chunk \"TRMD\" says") {
		t.Errorf("--check: exit %d, output %q", code, out.String())
	}
	out.Reset()
	runWith([]string{"--text", "--brief", broken}, nil, &out, &errs, false)
	if !strings.Contains(out.String(), "\nDJ data       Traktor\n") {
		t.Errorf("brief of unreadable data:\n%s", out.String())
	}
}

// A grouped picture's data starts after its group byte, so the sparse read
// takes it whole; its description and size match a full read.
func TestSparseGroupedPicture(t *testing.T) {
	desc := append([]byte{0xFF, 0xFE}, bytes.Repeat([]byte{'d', 0}, 3000)...)
	body := append([]byte{0, 1}, "image/jpeg\x00\x03"...)
	body = append(append(append(body, desc...), 0, 0), bytes.Repeat([]byte{0xAB}, 5000)...)
	frame := append([]byte("APIC"), byte(len(body)>>24), byte(len(body)>>16), byte(len(body)>>8), byte(len(body)), 0, 0x20)
	frame = append(frame, body...)
	path := writeFile(t, "g.mp3", v23Tag(frame), []byte{0xFF, 0xFB, 0x90, 0})
	full, _ := json.Marshal(readFileWith(path, true, false).Tags)
	sparse, _ := json.Marshal(readFileWith(path, false, false).Tags)
	if !bytes.Equal(full, sparse) {
		t.Errorf("sparse read differs:\n%s\n%s", full, sparse)
	}
}

// A picture frame running past its image's end is a note listing the frames
// buried there; the sparse read gives the same as a full read.
func TestPictureRunsPastImage(t *testing.T) {
	png := append([]byte{0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0}, "IEND\x01\x02\x03\x04"...)
	png = append(append(png[:8:8], bytes.Repeat([]byte{0, 0, 0, 2, 'd', 'a', 't', 'a', 1, 2, 9, 9, 9, 9}, 200)...), png[8:]...)
	old := append(frame23("TIT2", text("Old")), frame23("PRIV", append([]byte("TRAKTOR4\x00"), bytes.Repeat([]byte{7}, 3000)...))...)
	body := append(append([]byte{0}, "image/png\x00\x03\x00"...), append(png, old...)...)
	path := writeFile(t, "p.mp3", v23Tag(frame23("TIT2", text("New")), frame23("APIC", body)), []byte{0xFF, 0xFB, 0x90, 0})
	full, _ := json.Marshal(readFileWith(path, true, false).Tags)
	sparse, _ := json.Marshal(readFileWith(path, false, false).Tags)
	if !bytes.Equal(full, sparse) {
		t.Errorf("sparse read differs:\n%s\n%s", full, sparse)
	}
	var out, errs bytes.Buffer
	if code := runWith([]string{"--check", "--notes", path}, nil, &out, &errs, false); code != 0 || !strings.Contains(out.String(), "picture frame runs 3.0 KB past its image, holding frames TIT2 PRIV") {
		t.Errorf("exit %d: %q", code, out.String())
	}
}
