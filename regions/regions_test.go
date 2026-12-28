package regions

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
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

// sparseMatchesFull reports whether a sparse read of tag gives the parser
// the same bytes as reading it whole.
func sparseMatchesFull(t *testing.T, tag []byte) bool {
	t.Helper()
	at := func(o, n int64) ([]byte, error) { return tag[o : o+n], nil }
	got, err := sparseID3(at, 0, int64(len(tag)))
	if err != nil {
		t.Fatal(err)
	}
	return bytes.Equal(got, tag)
}

// A tag that sets the extended-header flag but is too short to hold the
// extended header's size is read whole, in ID3v2.3 and 2.4.
func TestSparseShortExtendedHeader(t *testing.T) {
	for _, major := range []byte{3, 4} {
		for _, body := range [][]byte{{}, {0, 0}, {0, 0, 0}} {
			tag := append(append([]byte{'I', 'D', '3', major, 0, 0x40}, ss(len(body))...), body...)
			if !sparseMatchesFull(t, tag) {
				t.Errorf("v2.%d with a %d-byte body: sparse read differs", major, len(body))
			}
		}
	}
}

// In UTF-16 a picture's description ends with two NULs at an even offset
// from its start.
func TestPictureHeadEndsUTF16(t *testing.T) {
	if !pictureHeadEnds(append([]byte{1}, "image/png\x00\x03a\x00\x00\x00"...), false) || pictureHeadEnds(append([]byte{1}, "image/png\x00\x03a\x00\x00"...), false) {
		t.Errorf("UTF-16 terminator not found at an even offset")
	}
}

// A sparse read stops walking at the parser's frame limit and reads the rest
// whole, and the parser still sees the same bytes.
func TestSparseFrameLimit(t *testing.T) {
	frames := bytes.Repeat(frame23("TIT2", text("x")), 3*maxFrames)
	tag := v23Tag(frames)
	reads := 0
	at := func(o, n int64) ([]byte, error) { reads++; return tag[o : o+n], nil }
	got, err := sparseID3(at, 0, int64(len(tag)))
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, tag) {
		t.Errorf("sparse read differs from the tag")
	}
	if reads > 2*maxFrames+10 {
		t.Errorf("%d reads for a tag of %d frames", reads, 3*maxFrames)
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

// A deep read skips each tag it finds whole, past the 1 MB chunks it reads
// in, so headers nested inside a tag aren't read as tags of their own, and it
// takes no tag that would overlap a region already found.
func TestMidTagsDontOverlap(t *testing.T) {
	const mb = 1 << 20
	file := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x55}, 3*mb/4)
	header := func(off, length int) {
		copy(file[off:], append(append([]byte("ID3\x03\x00\x00"), ss(length-10)...), "TIT2\x00\x00\x00\x01\x00\x00\x00"...))
	}
	outer := mb + 5
	header(outer, len(file)-outer-1000)
	for _, inner := range []int{mb + 500, 2*mb + 5} {
		header(inner, 1000)
	}
	// A region found before, which a tag starting just ahead of it would run
	// into.
	end := Region{Offset: int64(len(file) - 600), Bytes: file[len(file)-600:]}
	header(len(file)-800, 400)
	got, err := MidTags(bytes.NewReader(file), int64(len(file)), []Region{end})
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 || got[0].Offset != int64(outer) {
		var offs []int64
		for _, r := range got {
			offs = append(offs, r.Offset)
		}
		t.Errorf("tags at %v, want one at %d", offs, outer)
	}
}

// box is an MP4 box of the given kind around body.
func box(kind string, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	return append(binary.BigEndian.AppendUint32(nil, uint32(8+len(b))), append([]byte(kind), b...)...)
}

// Each region names the kind of tag it holds, and covers the tag's bytes.
func TestKinds(t *testing.T) {
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x00}, 100)
	apeFooter := make([]byte, 32)
	copy(apeFooter, "APETAGEX")
	binary.LittleEndian.PutUint32(apeFooter[8:], 2000)
	binary.LittleEndian.PutUint32(apeFooter[12:], 32)
	lyrics := "LYRICSBEGIN" + "IND0000210"
	lyrics2 := lyrics + fmt.Sprintf("%06d", len(lyrics)) + "LYRICS200"
	lyrics1 := "LYRICSBEGIN" + "some words" + "LYRICSEND"
	v1 := append([]byte("TAG"), make([]byte, 125)...)
	enhanced := append([]byte("TAG+"), make([]byte, 223)...)
	streaminfo := append([]byte{0x80, 0, 0, 34}, make([]byte, 34)...)
	cases := []struct {
		name  string
		parts [][]byte
		kinds []Kind
	}{
		{"mp3", [][]byte{v23Tag(frame23("TIT2", text("A"))), audio, apeFooter, []byte(lyrics2), v24Appended(frame24("TIT2", text("B"))), enhanced, v1},
			[]Kind{ID3v2, 0, APE, Lyrics3v2, ID3v2, EnhancedTAG, ID3v1}},
		{"lyrics3v1", [][]byte{audio, []byte(lyrics1), v1}, []Kind{0, Lyrics3v1, ID3v1}},
		{"flac", [][]byte{append([]byte("fLaC"), streaminfo...), audio}, []Kind{FLAC, 0}},
		{"mp4", [][]byte{box("ftyp", []byte("M4A \x00\x00\x00\x00")), box("moov", box("mvhd", make([]byte, 100))), box("mdat", audio)}, []Kind{0, MP4, 0}},
	}
	for _, c := range cases {
		file := bytes.Join(c.parts, nil)
		got, _, err := Find(bytes.NewReader(file), int64(len(file)))
		if err != nil {
			t.Fatal(err)
		}
		var want []Region
		var off int64
		for i, p := range c.parts {
			if c.kinds[i] != 0 {
				want = append(want, Region{off, p, c.kinds[i]})
			}
			off += int64(len(p))
		}
		show := func(rs []Region) string {
			var b strings.Builder
			for _, r := range rs {
				fmt.Fprintf(&b, "%s %d-%d; ", r.Kind, r.Offset, r.End())
			}
			return b.String()
		}
		if show(got) != show(want) {
			t.Errorf("%s: got %s\nwant %s", c.name, show(got), show(want))
		}
	}
}

// The span between the tags runs from the end of those at the start to the
// start of those at the end, and the head is its first bytes.
func TestScanBetween(t *testing.T) {
	start := v23Tag(frame23("TIT2", text("Start")))
	audio := bytes.Repeat([]byte{0xAA}, HeadLen+100)
	end := make([]byte, 128)
	copy(end, "TAG")
	file := bytes.Join([][]byte{start, audio, end}, nil)
	l, err := Scan(bytes.NewReader(file), int64(len(file)), true)
	if err != nil {
		t.Fatal(err)
	}
	want := Span{int64(len(start)), int64(len(start) + len(audio))}
	if l.Between != want || len(l.Regions) != 2 {
		t.Errorf("between %+v, %d regions; want %+v, 2", l.Between, len(l.Regions), want)
	}
	if !bytes.Equal(l.Head, audio[:HeadLen]) {
		t.Errorf("head is %d bytes, not the span's first %d", len(l.Head), HeadLen)
	}
}

// sparseFile is a file of size bytes, zero but for the parts placed in it
// by offset, so a test can describe a large file without holding it.
type sparseFile struct {
	size  int64
	parts map[int64][]byte
}

func (f sparseFile) ReadAt(b []byte, off int64) (int, error) {
	if off >= f.size {
		return 0, io.EOF
	}
	n := int(min(int64(len(b)), f.size-off))
	clear(b[:n])
	for at, p := range f.parts {
		if at < off+int64(n) && at+int64(len(p)) > off {
			lo := max(at, off)
			copy(b[lo-off:n], p[lo-at:])
		}
	}
	if n < len(b) {
		return n, io.EOF
	}
	return n, nil
}

// apeHeader is an APEv2 header or footer whose size covers n bytes.
func apeHeader(n int, header bool) []byte {
	b := make([]byte, apeBlock)
	copy(b, "APETAGEX")
	binary.LittleEndian.PutUint32(b[8:], 2000)
	binary.LittleEndian.PutUint32(b[apeSizeAt:], uint32(n))
	flags := uint32(apeHasHeader)
	if header {
		flags |= apeIsHeader
	}
	binary.LittleEndian.PutUint32(b[apeFlagsAt:], flags)
	return b
}

// Metadata over the 64 MB read is cut, but the span between the tags
// starts or ends where the metadata really does.
func TestCappedRegionsBoundTheAudio(t *testing.T) {
	const big = maxMetadata + 1<<20
	const audio = 1000
	// FLAC: STREAMINFO, then padding blocks of up to 16 MB, the last one
	// marked.
	flac := sparseFile{parts: map[int64][]byte{0: append([]byte("fLaC"), 0, 0, 0, 34)}}
	pos := int64(4 + 4 + 34)
	for left := int64(big); left > 0; {
		n := min(left, 1<<24-1)
		h := []byte{1, byte(n >> 16), byte(n >> 8), byte(n)}
		if left == n {
			h[0] |= flacLastBlock
		}
		flac.parts[pos] = h
		pos += 4 + n
		left -= n
	}
	flac.size = pos + audio
	startAPE := sparseFile{size: big + audio, parts: map[int64][]byte{0: apeHeader(big-apeBlock, true)}}
	endAPE := sparseFile{size: audio + big, parts: map[int64][]byte{audio + big - apeBlock: apeHeader(big, false)}}
	for name, c := range map[string]struct {
		file sparseFile
		want Span
	}{
		"flac":      {flac, Span{pos, pos + audio}},
		"start ape": {startAPE, Span{big, big + audio}},
		"end ape":   {endAPE, Span{0, audio}},
	} {
		l, err := Scan(c.file, c.file.size, true)
		if err != nil {
			t.Fatal(err)
		}
		if l.Between != c.want {
			t.Errorf("%s: between %+v, want %+v", name, l.Between, c.want)
		}
	}
}
