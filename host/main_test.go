package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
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

func text(s string) []byte { return append([]byte{3}, s...) }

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
	runJSON(t, writeFile(t, "bad.mp3", audio, bad), writeFile(t, "badl.mp3", []byte("LYRICSBEGIN999999LYRICS200")), writeFile(t, "cut.mp3", ape[:40]))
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
	if code := run([]string{"-h"}, &out, &errb, false); code != 0 || !strings.Contains(out.String(), "usage: id3") {
		t.Errorf("-h: %d %q", code, out.String())
	}
	if code := run(nil, &out, &errb, false); code != 2 {
		t.Errorf("no files: exit %d", code)
	}
	if code := run([]string{filepath.Join(t.TempDir(), "missing.mp3")}, &out, &errb, false); code != 1 {
		t.Errorf("missing file: exit %d", code)
	}
}
