package main

import (
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"

	"github.com/kch/7A65/regions"
)

// Audio is what the Roc reader says about a file's audio: the format, its
// numbers, and how they were found. A joined file's streams each have
// their own. The JSON output is the reader's own, kept whole.
type Audio struct {
	Format     string     `json:"format"`
	Version    string     `json:"version"`
	SampleRate *uint64    `json:"sample_rate"`
	Channels   *uint64    `json:"channels"`
	Mode       string     `json:"mode"`
	Bits       *uint64    `json:"bits"`
	Bitrate    *uint64    `json:"bitrate"`
	VBR        *bool      `json:"vbr"`
	Frames     *uint64    `json:"frames"`
	Samples    *uint64    `json:"samples"`
	DurationMS *uint64    `json:"duration_ms"`
	Encoder    string     `json:"encoder"`
	How        string     `json:"how"`
	InfoFrame  *InfoFrame `json:"info_frame"`
	Streams    []Audio    `json:"streams"`

	raw json.RawMessage
}

// InfoFrame is what an MPEG stream's info frame counts when the audio runs
// clearly past it or ends clearly short of it: frames and bytes, the
// length they make, and the bytes of audio past them or short of them,
// one of which is 0.
type InfoFrame struct {
	Frames     uint64  `json:"frames"`
	Bytes      uint64  `json:"bytes"`
	DurationMS *uint64 `json:"duration_ms"`
	BytesPast  uint64  `json:"bytes_past"`
	BytesShort uint64  `json:"bytes_short"`
}

// MarshalJSON writes the reader's own JSON.
func (a Audio) MarshalJSON() ([]byte, error) {
	if a.raw != nil {
		return a.raw, nil
	}
	type plain Audio
	return json.Marshal(plain(a))
}

// audioWindow is how much of a stretch of MPEG audio is read when the
// layout's head doesn't hold its first frame, or when a tag in the middle
// starts it: room for more junk before the first frame, and for the frames
// after it that tell whether the bit rate varies.
const audioWindow = 64 << 10

// audioSearch is how much is read, past the zero bytes it starts with, of
// a stretch whose first audioWindow bytes show no frame: room for the
// remnant of a tag with a picture in it. The Roc reader searches a stretch
// sent whole as far (Mpeg.search_len).
const audioSearch = 1 << 20

// zeroChunk is how much is read at a time looking for the end of the zero
// bytes a stretch starts with, which some writers pad with after the tags.
const zeroChunk = 64 << 10

// maxWalk is the longest stretch of MPEG audio --deep sends the Roc reader
// whole, so it can count the frames of a stream with no info frame. A
// longer one is sent as its start, like without --deep, and its length
// estimated.
const maxWalk = 256 << 20

// partHeader is the length of a packed part's header: its audio size, its
// length and whether it is whole.
const partHeader = 8 + 4 + 1

// audioPart is one stretch of audio for the Roc reader: the bytes of audio
// it stands for, and the bytes sent for it, or, for a part sent whole, the
// stretch, read from the file straight into the reader's buffer.
type audioPart struct {
	size    int64
	bytes   []byte
	stretch *regions.Span
}

// sent is how many bytes go to the reader for the part.
func (p audioPart) sent() int64 {
	if p.stretch != nil {
		return p.stretch.Len()
	}
	return int64(len(p.bytes))
}

// audioSpans cuts the span between a file's end tags where tags found in
// the middle sit, leaving the stretches of audio between them, empty ones
// dropped. found is in file order.
func audioSpans(between regions.Span, found []regions.Region) []regions.Span {
	var out []regions.Span
	cur := between.Start
	for _, r := range found {
		if r.Offset < cur || r.End() > between.End {
			continue
		}
		if r.Offset > cur {
			out = append(out, regions.Span{Start: cur, End: r.Offset})
		}
		cur = r.End()
	}
	if between.End > cur {
		out = append(out, regions.Span{Start: cur, End: between.End})
	}
	return out
}

// packedLen is the length of the parts laid end to end by packAudio.
func packedLen(parts []audioPart) int {
	n := 0
	for _, p := range parts {
		n += partHeader + int(p.sent())
	}
	return n
}

// packAudio lays the parts end to end in b, packedLen long, the way the
// Roc reader takes them: each part's audio size in 8 bytes and its length
// in 4, big-endian, a byte that is 1 when the part is whole, then its
// bytes, a whole part's read from f. A file cut short since its layout
// was read leaves zeros.
func packAudio(b []byte, f io.ReaderAt, parts []audioPart) error {
	for _, p := range parts {
		binary.BigEndian.PutUint64(b, uint64(p.size))
		binary.BigEndian.PutUint32(b[8:], uint32(p.sent()))
		b[12] = 0
		body := b[partHeader : partHeader+p.sent()]
		if p.stretch == nil {
			copy(body, p.bytes)
		} else {
			b[12] = 1
			n, err := f.ReadAt(body, p.stretch.Start)
			if err != nil && err != io.EOF {
				return err
			}
			clear(body[n:])
		}
		b = b[partHeader+p.sent():]
	}
	return nil
}

// pastZeros is where the zero bytes s starts with end, at most at its end.
func pastZeros(f io.ReaderAt, s regions.Span) (int64, error) {
	b := make([]byte, zeroChunk)
	for at := s.Start; at < s.End; at += zeroChunk {
		n, err := f.ReadAt(b[:min(zeroChunk, s.End-at)], at)
		if i := slices.IndexFunc(b[:n], func(x byte) bool { return x != 0 }); i >= 0 {
			return at + int64(i), nil
		}
		if err != nil {
			if err == io.EOF {
				break
			}
			return 0, err
		}
	}
	return s.End, nil
}

// readAudio asks the Roc reader about a file's audio: a FLAC file's
// metadata with the size of its audio frames, an MP4 file's moov box (none
// without it), or a part for each stretch of MPEG audio (see streamPart). found is in file
// order; regions in the middle of the audio split it. It returns the
// reader's JSON, empty when it found no audio.
func readAudio(f io.ReaderAt, l regions.Layout, found []regions.Region, deep bool) ([]byte, error) {
	if i := slices.IndexFunc(found, func(r regions.Region) bool { return r.Kind == regions.FLAC }); i >= 0 {
		return askAudio(f, []audioPart{{size: l.Between.Len(), bytes: found[i].Bytes}})
	}
	if i := slices.IndexFunc(found, func(r regions.Region) bool { return r.Kind == regions.MP4 }); i >= 0 {
		return askAudio(f, []audioPart{{bytes: found[i].Bytes}})
	}
	// An MP4 file whose moov box wasn't read has no audio to tell; its
	// boxes are not MPEG audio.
	if l.MP4 {
		return nil, nil
	}
	var parts []audioPart
	var raw []byte
	for _, s := range audioSpans(l.Between, found) {
		var head []byte
		if s.Start == l.Between.Start {
			head = l.Head
		}
		p, r, err := streamPart(f, s, head, deep)
		if err != nil {
			return nil, err
		}
		parts, raw = append(parts, p), r
	}
	if len(parts) == 1 && parts[0].stretch == nil {
		return raw, nil
	}
	return askAudio(f, parts)
}

// streamPart is the part sent for one stretch of MPEG audio, with the
// reader's JSON for it alone: its first bytes, head when given, read
// further while they show no frame and the stretch runs past them, to
// audioWindow, then audioSearch past the zero bytes it starts with. With
// deep, a stream whose length those bytes only estimate (no info frame,
// or one that miscounts the audio) is sent whole, up to maxWalk,
// so the reader counts its frames; the JSON is then the start's.
func streamPart(f io.ReaderAt, s regions.Span, head []byte, deep bool) (audioPart, []byte, error) {
	windows := []int64{audioWindow, audioSearch}
	p := audioPart{size: s.Len(), bytes: head[:min(int64(len(head)), s.Len())]}
	if head == nil {
		windows = windows[1:]
		var err error
		if p, err = windowPart(f, s, audioWindow); err != nil {
			return audioPart{}, nil, err
		}
	}
	raw, err := askAudio(f, []audioPart{p})
	for _, window := range windows {
		if err != nil || len(raw) > 0 || p.size <= p.sent() {
			break
		}
		if p, err = windowPart(f, s, window); err != nil {
			return audioPart{}, nil, err
		}
		raw, err = askAudio(f, []audioPart{p})
	}
	if err != nil {
		return audioPart{}, nil, err
	}
	if deep && s.Len() <= maxWalk && estimated(raw) {
		p = audioPart{size: s.Len(), stretch: &s}
	}
	return p, raw, nil
}

// windowPart is the first window bytes of the stretch s, past the zero
// bytes it starts with when window is audioSearch.
func windowPart(f io.ReaderAt, s regions.Span, window int64) (audioPart, error) {
	if window == audioSearch {
		start, err := pastZeros(f, s)
		if err != nil {
			return audioPart{}, err
		}
		s.Start = start
	}
	b := make([]byte, min(s.Len(), window))
	if _, err := f.ReadAt(b, s.Start); err != nil && err != io.EOF {
		return audioPart{}, err
	}
	return audioPart{size: s.Len(), bytes: b}, nil
}

// estimated reports whether the reader's JSON for one stream gives a
// length estimated from its size.
func estimated(raw []byte) bool {
	var a struct {
		How string `json:"how"`
	}
	return len(raw) > 0 && json.Unmarshal(raw, &a) == nil && a.How == "estimate"
}

// askAudio hands the parts to the Roc reader, packed in a buffer it takes
// over, so a whole stretch is held once.
func askAudio(f io.ReaderAt, parts []audioPart) ([]byte, error) {
	return audioOf(packedLen(parts), func(b []byte) error { return packAudio(b, f, parts) })
}

// decodeAudio decodes the reader's JSON; nil when it found no audio.
func decodeAudio(raw []byte) (*Audio, error) {
	if len(raw) == 0 {
		return nil, nil
	}
	var a Audio
	if err := json.Unmarshal(raw, &a); err != nil {
		return nil, fmt.Errorf("audio reader returned bad JSON: %w", err)
	}
	a.raw = raw
	return &a, nil
}

// audioLine is the audio in one line: the format and bit rate, the sample
// rate, bit depth and channels, and the length, as
// "MP3 256 kbps VBR · 44.1 kHz stereo · 7:20.7". A joined file adds how
// many streams it holds.
func audioLine(a Audio) string {
	format := strings.ToUpper(a.Format)
	if format == "" {
		format = "MPEG"
	}
	head := []string{format}
	if a.Bitrate != nil {
		head = append(head, fmt.Sprintf("%d kbps", *a.Bitrate))
	}
	if a.VBR != nil && *a.VBR {
		head = append(head, "VBR")
	}
	var sound []string
	if a.SampleRate != nil {
		sound = append(sound, strconv.FormatFloat(float64(*a.SampleRate)/1000, 'f', -1, 64)+" kHz")
	}
	if a.Bits != nil {
		sound = append(sound, fmt.Sprintf("%d-bit", *a.Bits))
	}
	if a.Channels != nil {
		sound = append(sound, channelsText(*a.Channels))
	}
	parts := []string{strings.Join(head, " ")}
	if len(sound) > 0 {
		parts = append(parts, strings.Join(sound, " "))
	}
	if a.DurationMS != nil {
		parts = append(parts, lengthText(*a.DurationMS))
	}
	if len(a.Streams) > 0 {
		parts = append(parts, plural(len(a.Streams), "stream"))
	}
	return strings.Join(parts, " · ")
}

// audioSource says where the full view's audio numbers come from, with the
// encoder when one is named, and the length an info frame counts when the
// audio runs past it. Joined streams give where their numbers come from
// when they all agree, else nothing.
func audioSource(a Audio) string {
	if len(a.Streams) > 0 {
		first := audioSource(a.Streams[0])
		for _, s := range a.Streams[1:] {
			if audioSource(s) != first {
				return ""
			}
		}
		return first
	}
	how := map[string]string{
		"xing":       "counted by its info frame",
		"counted":    "counted frame by frame",
		"estimate":   "estimated from its size",
		"moov":       "from the moov box",
		"streaminfo": "from STREAMINFO",
	}[a.How]
	s := strings.Join(slices.DeleteFunc([]string{a.Encoder, how}, func(s string) bool { return s == "" }), ", ")
	if a.InfoFrame != nil && a.InfoFrame.DurationMS != nil {
		s += "; its info frame says " + lengthText(*a.InfoFrame.DurationMS)
	}
	return s
}

func channelsText(n uint64) string {
	switch n {
	case 1:
		return "mono"
	case 2:
		return "stereo"
	}
	return fmt.Sprintf("%d channels", n)
}

// lengthText is a length in milliseconds as minutes, seconds and tenths,
// with hours when it has any: "7:20.7", "1:02:03.4".
func lengthText(ms uint64) string {
	tenths := (ms + 50) / 100
	h, m, s, t := tenths/36000, tenths/600%60, tenths/10%60, tenths%10
	if h > 0 {
		return fmt.Sprintf("%d:%02d:%02d.%d", h, m, s, t)
	}
	return fmt.Sprintf("%d:%02d.%d", m, s, t)
}

// audioNotes says when a stream's audio runs clearly past what its info
// frame counts, which a joined file does, or ends clearly short of it, as
// a cut download does: by how many bytes and about how long, and the
// length the info frame counts.
func audioNotes(a *Audio) []string {
	if a == nil {
		return nil
	}
	var out []string
	for _, s := range append([]Audio{*a}, a.Streams...) {
		if s.InfoFrame != nil {
			out = append(out, miscountText(s))
		}
	}
	return out
}

// miscountText says how far a stream's audio runs past its info frame's
// count or ends short of it: the difference between the stream's length
// and the info frame's is the time.
func miscountText(s Audio) string {
	info := s.InfoFrame
	counts := ""
	if info.DurationMS != nil {
		counts = " (" + lengthText(*info.DurationMS) + ")"
	}
	// about is the time between the two lengths when the bytes and the
	// lengths agree on which is longer.
	about := func(longer, shorter *uint64) string {
		if longer == nil || shorter == nil || *longer <= *shorter {
			return ""
		}
		return " (about " + roughLength(*longer-*shorter) + ")"
	}
	if info.BytesShort > 0 {
		return "audio ends " + bytesText(info.BytesShort) + about(info.DurationMS, s.DurationMS) + " short of what its info frame counts" + counts + ", maybe a cut download"
	}
	// The time past the count is known only when the frames were walked:
	// audio after the count is often another encode, at a bit rate the
	// info frame's average says nothing about.
	past := ""
	if s.How == "counted" {
		past = about(s.DurationMS, info.DurationMS)
	}
	return "audio runs " + bytesText(info.BytesPast) + past + " past what its info frame counts" + counts + ", maybe a joined file"
}

// roughLength is a length in milliseconds to the nearest second: "14 s"
// under a minute, else minutes and seconds, "4:03".
func roughLength(ms uint64) string {
	secs := (ms + 500) / 1000
	if secs < 60 {
		return fmt.Sprintf("%d s", secs)
	}
	return fmt.Sprintf("%d:%02d", secs/60, secs%60)
}
