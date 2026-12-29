package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/kch/7A65/regions"
)

// mpegFrame is an MPEG-1 layer III frame of 128 kbps at 44.1 kHz, joint
// stereo, 417 bytes, holding tag after its header and side information,
// where an info frame's tag goes.
func mpegFrame(tag []byte) []byte {
	b := make([]byte, 417)
	copy(b, []byte{0xFF, 0xFB, 0x90, 0x40})
	copy(b[36:], tag)
	return b
}

// infoTag is an Info tag counting frames and bytes.
func infoTag(frames, size int) []byte {
	b := append([]byte("Info"), 0, 0, 0, 3)
	b = binary.BigEndian.AppendUint32(b, uint32(frames))
	return binary.BigEndian.AppendUint32(b, uint32(size))
}

// stream is an info frame counting n frames, then those frames.
func stream(n int) []byte {
	return append(mpegFrame(infoTag(n, (n+1)*417)), bytes.Repeat(mpegFrame(nil), n)...)
}

func TestAudioOfAnMP3(t *testing.T) {
	path := writeFile(t, "a.mp3", v23Tag(frame23("TIT2", text("Sound"))), stream(1000), v1("V1 Title", 4, 17))
	r := runJSON(t, path)[0]
	a := r.Audio
	if a == nil || a.Format != "mp3" || a.How != "xing" || num(a.Frames) != 1000 || num(a.DurationMS) != 26122 || num(a.Bitrate) != 128 {
		t.Fatalf("audio %+v", a)
	}
	var out bytes.Buffer
	run([]string{"--json", path}, &out, &out, false)
	if !strings.Contains(out.String(), `"size":`) || !strings.Contains(out.String(), `"audio":{"format":"mp3","version":"MPEG-1 Layer III","sample_rate":44100,"channels":2,"mode":"joint stereo","bitrate":128,"vbr":false,"frames":1000,"duration_ms":26122,"how":"xing"},"tags":[`) {
		t.Errorf("JSON audio:\n%s", out.String())
	}
	out.Reset()
	run([]string{"--text", "--brief", path}, &out, &out, false)
	if !strings.Contains(out.String(), "Audio         MP3 128 kbps · 44.1 kHz stereo · 0:26.1\n") {
		t.Errorf("brief:\n%s", out.String())
	}
	out.Reset()
	run([]string{"--text", path}, &out, &out, false)
	if !strings.Contains(out.String(), "  audio MP3 128 kbps · 44.1 kHz stereo · 0:26.1 (counted by its info frame)\n") {
		t.Errorf("full view:\n%s", out.String())
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

// Junk past the head Scan reads before the first frame is found by a longer
// read.
func TestAudioPastTheHead(t *testing.T) {
	path := writeFile(t, "j.mp3", v23Tag(frame23("TIT2", text("Sound"))), make([]byte, regions.HeadLen+10), stream(10))
	if a := runJSON(t, path)[0].Audio; a == nil || num(a.Frames) != 10 {
		t.Errorf("audio %+v", a)
	}
}

// A first frame past the first 64 KB is found by a longer read: after zero
// padding of any length, or after up to a megabyte of other bytes, such as
// the remnant of a tag with a picture in it.
func TestAudioFarIn(t *testing.T) {
	junk := bytes.Repeat([]byte{0x89, 0x50, 0x4E, 0x47}, 100<<10/4)
	for name, before := range map[string][]byte{"zeros": make([]byte, 2<<20), "remnant": junk} {
		path := writeFile(t, name+".mp3", v23Tag(frame23("TIT2", text("Far"))), before, stream(10))
		if a := runJSON(t, path)[0].Audio; a == nil || num(a.Frames) != 10 || a.How != "xing" {
			t.Errorf("%s: audio %+v", name, a)
		}
	}
}

// An MP4 file whose moov box isn't read has no audio object, though its
// boxes hold bytes that read as MPEG frames.
func TestMP4WithoutMoovHasNoAudio(t *testing.T) {
	path := writeFile(t, "nomoov.m4a", mp4Ftyp, mp4Box("mdat", stream(100)))
	r := runJSON(t, path)[0]
	if r.Audio != nil || !slices.Contains(r.Notes, "MP4 file with no moov box") {
		t.Errorf("audio %+v, notes %q", r.Audio, r.Notes)
	}
}

// Two streams with a tag between them: without --deep the audio runs past
// what the first info frame counts, which is a note; with --deep each
// stream is read on its own.
func TestJoinedAudio(t *testing.T) {
	path := writeFile(t, "joined.mp3", v23Tag(frame23("TIT2", text("One"))), stream(300), v23Tag(frame23("TIT2", text("Two"))), stream(200), v1("V1 Title", 4, 17))
	a := runJSON(t, path)[0].Audio
	if a == nil || a.How != "estimate" || a.InfoFrame == nil || a.InfoFrame.Frames != 300 || a.Frames != nil {
		t.Fatalf("audio %+v", a)
	}
	var out, errs bytes.Buffer
	if code := run([]string{"--check", path}, &out, &errs, false); code != 0 || out.Len() != 0 {
		t.Errorf("--check: exit %d, %q", code, out.String())
	}
	code := run([]string{"--check", "--notes", path}, &out, &errs, false)
	if want := "note: audio runs 81.9 KB past what its info frame counts (0:07.8), maybe a joined file"; code != 0 || !strings.Contains(out.String(), want) {
		t.Errorf("--check --notes: exit %d, %q", code, out.String())
	}
	out.Reset()
	run([]string{"--json", "--deep", path}, &out, &errs, false)
	var r FileResult
	if err := json.Unmarshal(out.Bytes(), &r); err != nil {
		t.Fatal(err)
	}
	d := r.Audio
	if d == nil || len(d.Streams) != 2 || num(d.Streams[0].Frames) != 300 || num(d.Streams[1].Frames) != 200 || num(d.DurationMS) != 13061 {
		t.Fatalf("deep audio %+v", d)
	}
	if line := audioLine(*d); line != "MP3 128 kbps · 44.1 kHz stereo · 0:13.1 · 2 streams" {
		t.Errorf("deep line %q", line)
	}
	// The full view gives where the numbers come from when the streams
	// agree, and nothing when they don't.
	mixed := writeFile(t, "mixed.mp3", v23Tag(frame23("TIT2", text("One"))), stream(300), v23Tag(frame23("TIT2", text("Two"))), bytes.Repeat(mpegFrame(nil), 200))
	for file, want := range map[string]string{
		path:  "  audio MP3 128 kbps · 44.1 kHz stereo · 0:13.1 · 2 streams (counted by its info frame)\n",
		mixed: "  audio MP3 128 kbps · 44.1 kHz stereo · 0:13.1 · 2 streams\n",
	} {
		out.Reset()
		run([]string{"--text", "--deep", file}, &out, &errs, false)
		if !strings.Contains(out.String(), want) {
			t.Errorf("full view:\n%s", out.String())
		}
	}
}

// Audio past what its info frame counts, with no tag between: estimated
// from its size, and with --deep counted frame by frame; either way the
// info frame's count and length are kept, and the note says how far past
// them the audio runs.
func TestPastInfoAudio(t *testing.T) {
	path := writeFile(t, "past.mp3", v23Tag(frame23("TIT2", text("Past"))), mpegFrame(infoTag(10, 11*417)), bytes.Repeat(mpegFrame(nil), 300), v1("V1 Title", 4, 17))
	a := runJSON(t, path)[0].Audio
	if a == nil || a.How != "estimate" || a.InfoFrame == nil || num(a.InfoFrame.DurationMS) != 261 || a.InfoFrame.BytesPast != 120930 {
		t.Fatalf("audio %+v", a)
	}
	var out, errs bytes.Buffer
	run([]string{"--json", "--deep", path}, &out, &errs, false)
	if !strings.Contains(out.String(), `"frames":300,"duration_ms":7837,"how":"counted","info_frame":{"frames":10,"bytes":4587,"duration_ms":261,"bytes_past":120930}}`) {
		t.Errorf("deep JSON:\n%s", out.String())
	}
	// The time past the count is given only from the frames walked, with
	// --deep: audio past the count can be another encode, at a bit rate the
	// info frame doesn't know.
	for _, c := range []struct {
		args  []string
		about string
	}{{[]string{"--check", "--notes", path}, ""}, {[]string{"--check", "--notes", "--deep", path}, " (about 8 s)"}} {
		out.Reset()
		run(c.args, &out, &errs, false)
		if want := "note: audio runs 118.1 KB" + c.about + " past what its info frame counts (0:00.3), maybe a joined file"; !strings.Contains(out.String(), want) {
			t.Errorf("%v: %q", c.args, out.String())
		}
	}
	out.Reset()
	run([]string{"--text", "--deep", path}, &out, &errs, false)
	if !strings.Contains(out.String(), "  audio MP3 128 kbps · 44.1 kHz stereo · 0:07.8 (counted frame by frame; its info frame says 0:00.3)\n") {
		t.Errorf("full view:\n%s", out.String())
	}
	out.Reset()
	run([]string{"--text", "--brief", "--deep", path}, &out, &errs, false)
	if !strings.Contains(out.String(), "Audio         MP3 128 kbps · 44.1 kHz stereo · 0:07.8\n") {
		t.Errorf("brief:\n%s", out.String())
	}
}

// Audio clearly short of what its info frame counts, as a cut download is,
// is estimated from its size, or with --deep counted frame by frame, and
// the note says how far short of the count it ends.
func TestShortOfInfoAudio(t *testing.T) {
	path := writeFile(t, "cut.mp3", v23Tag(frame23("TIT2", text("Cut"))), mpegFrame(infoTag(1000, 417000)), bytes.Repeat(mpegFrame(nil), 300))
	a := runJSON(t, path)[0].Audio
	if a == nil || a.How != "estimate" || a.InfoFrame == nil || a.InfoFrame.BytesShort != 291483 || a.InfoFrame.BytesPast != 0 || num(a.DurationMS) != 7863 {
		t.Fatalf("audio %+v", a)
	}
	var out, errs bytes.Buffer
	for _, args := range [][]string{{"--check", "--notes", path}, {"--check", "--notes", "--deep", path}} {
		out.Reset()
		run(args, &out, &errs, false)
		if want := "note: audio ends 284.7 KB (about 18 s) short of what its info frame counts (0:26.1), maybe a cut download"; !strings.Contains(out.String(), want) {
			t.Errorf("%v: %q", args, out.String())
		}
	}
	out.Reset()
	run([]string{"--json", "--deep", path}, &out, &errs, false)
	if !strings.Contains(out.String(), `"frames":300,"duration_ms":7837,"how":"counted","info_frame":{"frames":1000,"bytes":417000,"duration_ms":26122,"bytes_short":291483}}`) {
		t.Errorf("deep JSON:\n%s", out.String())
	}
}

// With --deep, a stretch is sent whole only when its length would be
// estimated: a stream with an info frame that counts it is read from its
// start.
func TestDeepSendsWholeOnlyToWalk(t *testing.T) {
	for name, c := range map[string]struct {
		audio []byte
		whole bool
	}{
		"counted":   {stream(100), false},
		"uncounted": {bytes.Repeat(mpegFrame(nil), 100), true},
		"past":      {append(mpegFrame(infoTag(10, 11*417)), bytes.Repeat(mpegFrame(nil), 300)...), true},
	} {
		f, err := os.Open(writeFile(t, name+".mp3", c.audio))
		if err != nil {
			t.Fatal(err)
		}
		s := regions.Span{Start: 0, End: int64(len(c.audio))}
		p, _, err := streamPart(f, s, c.audio[:regions.HeadLen], true)
		f.Close()
		if err != nil || (p.stretch != nil) != c.whole {
			t.Errorf("%s: whole %v, err %v", name, p.stretch != nil, err)
		}
	}
}

// A stream with no info frame is estimated from its size, and with --deep
// counted frame by frame; one with an info frame keeps its count.
func TestCountedAudio(t *testing.T) {
	cbr := bytes.Repeat(mpegFrame(nil), 1000)
	path := writeFile(t, "plain.mp3", v23Tag(frame23("TIT2", text("Plain"))), cbr, []byte("junk"), v1("V1 Title", 4, 17))
	if a := runJSON(t, path)[0].Audio; a == nil || a.How != "estimate" || a.Frames != nil {
		t.Fatalf("audio %+v", a)
	}
	var out, errs bytes.Buffer
	run([]string{"--json", "--deep", path}, &out, &errs, false)
	var r FileResult
	if err := json.Unmarshal(out.Bytes(), &r); err != nil {
		t.Fatal(err)
	}
	if a := r.Audio; a == nil || a.How != "counted" || num(a.Frames) != 1000 || num(a.DurationMS) != 26122 || num(a.Bitrate) != 128 {
		t.Fatalf("deep audio %+v", a)
	}
	if !strings.Contains(out.String(), `"how":"counted","trailing":4}`) {
		t.Errorf("deep JSON:\n%s", out.String())
	}
	out.Reset()
	run([]string{"--text", "--deep", path}, &out, &errs, false)
	if !strings.Contains(out.String(), "  audio MP3 128 kbps · 44.1 kHz stereo · 0:26.1 (counted frame by frame)\n") {
		t.Errorf("full view:\n%s", out.String())
	}
	counted := writeFile(t, "counted.mp3", stream(100))
	out.Reset()
	run([]string{"--json", "--deep", counted}, &out, &errs, false)
	if !strings.Contains(out.String(), `"frames":100,"duration_ms":2612,"how":"xing"}`) {
		t.Errorf("deep info frame JSON:\n%s", out.String())
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

// A buffer that can't be filled goes back to Roc's allocator.
func TestAudioFillFails(t *testing.T) {
	failed := errors.New("short read")
	if raw, err := audioOf(100, func([]byte) error { return failed }); raw != nil || err != failed {
		t.Errorf("audioOf = %q, %v", raw, err)
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

func TestAudioSpans(t *testing.T) {
	mid := regions.Region{Offset: 50, Bytes: make([]byte, 10)}
	between := regions.Span{Start: 10, End: 100}
	got := audioSpans(between, []regions.Region{{Offset: 0, Bytes: make([]byte, 10)}, mid, {Offset: 100, Bytes: make([]byte, 128)}})
	want := []regions.Span{{Start: 10, End: 50}, {Start: 60, End: 100}}
	if len(got) != 2 || got[0] != want[0] || got[1] != want[1] {
		t.Errorf("spans %+v, want %+v", got, want)
	}
	if got := audioSpans(regions.Span{Start: 10, End: 60}, []regions.Region{mid}); len(got) != 1 || got[0] != (regions.Span{Start: 10, End: 50}) {
		t.Errorf("a tag ending the span leaves %+v", got)
	}
}

func TestLengthText(t *testing.T) {
	for ms, want := range map[uint64]string{440738: "7:20.7", 0: "0:00.0", 59960: "1:00.0", 3723400: "1:02:03.4"} {
		if got := lengthText(ms); got != want {
			t.Errorf("lengthText(%d) = %q, want %q", ms, got, want)
		}
	}
}

func TestAudioLine(t *testing.T) {
	u := func(n uint64) *uint64 { return &n }
	yes := true
	mp3 := Audio{Format: "mp3", Bitrate: u(256), VBR: &yes, SampleRate: u(44100), Channels: u(2), DurationMS: u(440738)}
	flac := Audio{Format: "flac", Bitrate: u(905), SampleRate: u(96000), Bits: u(24), Channels: u(1), DurationMS: u(1000)}
	for _, c := range []struct {
		a    Audio
		want string
	}{
		{mp3, "MP3 256 kbps VBR · 44.1 kHz stereo · 7:20.7"},
		{flac, "FLAC 905 kbps · 96 kHz 24-bit mono · 0:01.0"},
	} {
		if got := audioLine(c.a); got != c.want {
			t.Errorf("audioLine = %q, want %q", got, c.want)
		}
	}
}
