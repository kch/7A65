package main

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"
)

func flacBlock(kind byte, last bool, body []byte) []byte {
	if last {
		kind |= 0x80
	}
	return append([]byte{kind, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
}

// streaminfo is 44100 Hz, 2 channels, 16 bits, 1000000 frames.
func streaminfo() []byte {
	b := make([]byte, 34)
	copy(b[10:], []byte{0x0A, 0xC4, 0x42, 0xF0, 0x00, 0x0F, 0x42, 0x40})
	return b
}

func vorbisComments(comments ...string) []byte {
	add := func(b []byte, s string) []byte {
		return append(binary.LittleEndian.AppendUint32(b, uint32(len(s))), s...)
	}
	b := binary.LittleEndian.AppendUint32(add(nil, "vendor"), uint32(len(comments)))
	for _, c := range comments {
		b = add(b, c)
	}
	return b
}

func flacPicture(kind uint32, data string) []byte {
	b := binary.BigEndian.AppendUint32(nil, kind)
	b = append(binary.BigEndian.AppendUint32(b, 9), "image/png"...)
	b = binary.BigEndian.AppendUint32(b, 0)
	b = append(b, make([]byte, 16)...)
	return append(binary.BigEndian.AppendUint32(b, uint32(len(data))), data...)
}

func TestFLACBetweenID3Tags(t *testing.T) {
	front := v23Tag(frame23("TIT2", text("Glued Title")))
	meta := bytes.Join([][]byte{
		[]byte("fLaC"),
		flacBlock(0, false, streaminfo()),
		flacBlock(4, false, vorbisComments("title=Flac Title", "ARTIST=Placeholder Band", "TRACKNUMBER=2", "TRACKTOTAL=9")),
		flacBlock(6, false, flacPicture(4, "back")),
		flacBlock(6, false, flacPicture(3, "front")),
		flacBlock(1, true, make([]byte, 100)),
	}, nil)
	audio := bytes.Repeat([]byte{0xFF, 0xF8, 0x69, 0x08}, 200)
	path := writeFile(t, "a.flac", front, meta, audio, v1("V1 Title", 2, 17))

	r := runJSON(t, path)[0]
	var kinds []string
	for _, tag := range r.Tags {
		kinds = append(kinds, tag.Kind)
	}
	if got := strings.Join(kinds, " "); got != "id3v2 flac id3v1" {
		t.Fatalf("tags %q", got)
	}
	f := r.Tags[1]
	if f.Offset != int64(len(front)) || f.Size != int64(len(meta)) {
		t.Errorf("region at %d size %d, want %d size %d", f.Offset, f.Size, len(front), len(meta))
	}
	if c := f.Clean; str(c.Title) != "Flac Title" || num(c.Track) != 2 || num(c.TrackTotal) != 9 || c.Pictures != 2 {
		t.Errorf("clean %+v", c)
	}
	if got := strings.Join(texts(f.Frames[0].Values), " "); got != "sample_rate=44100 channels=2 bits=16 frames=1000000" {
		t.Errorf("streaminfo %q", got)
	}
	if len(f.Warnings) != 0 || len(r.Notes) != 0 {
		t.Errorf("warnings %q notes %q", f.Warnings, r.Notes)
	}
	if got := string(readFileWith(path, true, false).Cover); got != "front" {
		t.Errorf("cover %q", got)
	}
	if got := str(mainTag(r.Tags).Clean.Title); got != "Flac Title" {
		t.Errorf("main tag title %q", got)
	}
	if n := liveAllocs(); n != 0 {
		t.Errorf("%d Roc allocations left", n)
	}
}

func TestDamagedFLAC(t *testing.T) {
	start := append([]byte("fLaC"), flacBlock(0, false, streaminfo())...)
	rs := runJSON(t,
		writeFile(t, "past.flac", start, []byte{4, 0xFF, 0xFF, 0xFF, 1, 2}),
		writeFile(t, "nolast.flac", start),
		writeFile(t, "sync.flac", start, bytes.Repeat([]byte{0xFF, 0xF8}, 100)),
		writeFile(t, "bare.flac", []byte("fLaC")),
	)
	for i, r := range rs {
		if len(r.Tags) != 1 || len(r.Tags[0].Warnings) == 0 {
			t.Errorf("file %d: %+v", i, r.Tags)
		}
	}
	if got := rs[2].Tags[0].Size; got != int64(len(start)+4) {
		t.Errorf("walk past block type 127: %d bytes", got)
	}
}
