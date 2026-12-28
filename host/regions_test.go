package main

import (
	"bytes"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"unsafe"
)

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
	path := writeFile(t, "ext.mp3", []byte("ID3\x03\x00\x40"), ss(2), []byte{0, 0}, []byte{0xFF, 0xFB, 0x90, 0})
	if r := readFileWith(path, false, false); r.Error != "" || len(r.Tags) != 1 {
		t.Errorf("read: %+v", r)
	}
}

// A picture whose MIME type or description runs past the head a sparse read
// keeps is read whole, so the parser sees what a full read gives it.
func TestSparseLongPictureHead(t *testing.T) {
	long := bytes.Repeat([]byte{'D'}, 1500)
	long16 := bytes.Repeat([]byte{'D', 0}, 750)
	img := bytes.Repeat([]byte{0xAB}, 5000)
	apic := func(enc byte, mime string, desc []byte, term []byte) []byte {
		b := append([]byte{enc}, mime...)
		b = append(append(append(b, 0, 3), desc...), term...)
		return append(b, img...)
	}
	pic := append(append(append([]byte{0}, "JPG\x03"...), long...), 0)
	pic = append(pic, img...)
	v22 := func(id string, b []byte) []byte {
		body := append(append([]byte(id), byte(len(b)>>16), byte(len(b)>>8), byte(len(b))), b...)
		return append(append([]byte("ID3\x02\x00\x00"), ss(len(body))...), body...)
	}
	cases := map[string][]byte{
		"long description":         v23Tag(frame23("TIT2", text("T")), frame23("APIC", apic(0, "image/jpeg", long, []byte{0}))),
		"long UTF-16 description":  v23Tag(frame23("APIC", apic(1, "image/jpeg", long16, []byte{0, 0}))),
		"long MIME type":           v23Tag(frame23("APIC", apic(0, "image/"+string(long), []byte("front"), []byte{0}))),
		"long ID3v2.2 description": v22("PIC", pic),
		"long v2.4 description":    v24Appended(frame24("APIC", apic(3, "image/png", long, []byte{0}))),
		"short head, long picture": v23Tag(frame23("APIC", apic(0, "image/jpeg", []byte("front"), []byte{0}))),
	}
	for name, tag := range cases {
		path := writeFile(t, "p.mp3", tag, []byte{0xFF, 0xFB, 0x90, 0})
		full, _ := json.Marshal(readFileWith(path, true, false).Tags)
		sparse, _ := json.Marshal(readFileWith(path, false, false).Tags)
		if !bytes.Equal(full, sparse) {
			t.Errorf("%s: sparse read differs:\n%s\n%s", name, full, sparse)
		}
	}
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

// An ID3v2.3 tag appended at the end of a file short enough for the stacked
// tags' gap search to find it, before an ID3v1 tag, gets no note: it sits
// where an appended tag belongs.
func TestAppendedTagInShortFile(t *testing.T) {
	first := v23Tag(frame23("TIT2", text("First")))
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x11}, 50)
	appended := v23Tag(frame23("TIT2", text("Appended")))
	r := runJSON(t, writeFile(t, "short.mp3", first, audio, appended, v1("V1 Title", 0, 255)))[0]
	if got := kinds(r); got != "id3v2 2.3.0|id3v2 2.3.0|id3v1 1.0" || r.Tags[1].Offset != int64(len(first)+len(audio)) {
		t.Errorf("tags %s: %+v", got, r.Tags)
	}
	if len(r.Notes) != 0 {
		t.Errorf("notes %q", r.Notes)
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
	end := region{int64(len(file) - 600), file[len(file)-600:]}
	header(len(file)-800, 400)
	got, err := midTags(bytes.NewReader(file), int64(len(file)), []region{end})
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

// A frame's offset, added to its tag's, is where the bytes its size counts
// start in the file, in every kind of tag: ID3v2 frame data, APE item
// values, FLAC blocks and comments, MP4 item boxes, Lyrics3 fields and ID3v1
// fields.
func TestFrameOffsets(t *testing.T) {
	audio := bytes.Repeat([]byte{0xFF, 0xFB, 0x90, 0x00}, 100)
	apic := append(append([]byte{0}, "image/jpeg\x00\x03front\x00"...), bytes.Repeat([]byte{0xAB}, 3000)...)
	flac := append([]byte("fLaC"), flacBlock(0, false, streaminfo())...)
	flac = append(flac, flacBlock(4, true, vorbisComments("TITLE=Flac Title", "ARTIST=Someone"))...)
	files := [][]byte{
		bytes.Join([][]byte{
			v23Tag(frame23("TIT2", text("Start")), frame23("APIC", apic)),
			audio,
			apeTag(apeItem("Title", 0, "APE Title")),
			lyrics3v2([2]string{"IND", "10"}, [2]string{"ETT", "Lyrics Title"}),
			v24Appended(frame24("TIT2", text("Appended"))),
			v1("V1 Title", 4, 17),
		}, nil),
		append(flac, audio...),
		bytes.Join([][]byte{mp4Ftyp, mp4Moov(mp4Items...), mp4Mdat}, nil),
	}
	for i, file := range files {
		r := runJSON(t, writeFile(t, "o.bin", file))[0]
		frames := 0
		for _, tag := range r.Tags {
			for _, f := range tag.Frames {
				at := tag.Offset + f.Offset
				got := file[at : at+f.Size]
				var want []byte
				switch {
				case tag.Kind == "id3v2":
					// The frame's header, which names it, ends where its data starts.
					got, want = file[at-10:at-6], []byte(f.ID)
				case tag.Kind == "ape" || tag.Kind == "lyrics3":
					want = []byte(f.Values[0].Text)
				case tag.Kind == "flac" && f.Type == "text" && f.ID != "VORBIS_COMMENT" && f.ID != "STREAMINFO":
					want = []byte(f.ID + "=" + f.Values[0].Text)
				case tag.Kind == "mp4":
					// The item box's kind, read as Latin-1.
					got, want = []byte(string([]rune{rune(got[4]), rune(got[5]), rune(got[6]), rune(got[7])})), []byte(f.ID)
				case tag.Kind == "id3v1" && f.ID == "title":
					got, want = file[at:at+8], []byte("V1 Title")
				default:
					continue
				}
				frames++
				if !bytes.Equal(got, want) {
					t.Errorf("file %d, %s %s at %d: %q, want %q", i, tag.Kind, f.ID, at, got, want)
				}
			}
		}
		if frames < 2 {
			t.Errorf("file %d: only %d frames checked", i, frames)
		}
	}
}

// A text frame past the limit isn't put in the JSON: the frame says it's too
// big, the clean field is listed under too_big, the views show it, --check
// calls it a problem, and the frame's offset and size find its bytes in the
// file.
func TestTooBigText(t *testing.T) {
	title := append([]byte{0}, bytes.Repeat([]byte("Long title "), 200000)...)
	path := writeFile(t, "big.mp3", v23Tag(frame23("TIT2", title), frame23("TPE1", text("Someone"))), []byte{0xFF, 0xFB, 0x90, 0})
	var out, errs bytes.Buffer
	if code := runWith([]string{"--json", path}, nil, &out, &errs, false); code != 0 {
		t.Fatalf("exit %d: %s", code, errs.String())
	}
	if out.Len() > 4096 {
		t.Errorf("JSON is %d bytes", out.Len())
	}
	r := runJSON(t, path)[0]
	tag := r.Tags[0]
	f := tag.Frames[0]
	if f.Type != "too-big" || num(f.DataSize) != uint64(len(title)) || f.Unsynchronized != "no" || f.Encoding != "latin-1" {
		t.Errorf("frame %+v", f)
	}
	if len(tag.Clean.TooBig) != 1 || tag.Clean.TooBig[0] != (Big{"title", uint64(len(title))}) || tag.Clean.Title != nil || str(tag.Clean.Artist) != "Someone" {
		t.Errorf("clean %+v", tag.Clean)
	}
	file, _ := os.ReadFile(path)
	if at := tag.Offset + f.Offset; !bytes.Equal(file[at:at+f.Size], title) {
		t.Errorf("frame bytes at %d differ from the title", at)
	}
	views := map[string][]string{
		"--text":  {"title        (2.1 MB, too big to read)", "TIT2  2.1 MB of text, too big to read"},
		"--brief": {"Name          (2.1 MB, too big to read)"},
		"--check": {"ID3v2.3.0: title is 2.1 MB, too big to read"},
	}
	for view, wants := range views {
		out.Reset()
		args := []string{"--text", view, path}
		if view == "--text" || view == "--check" {
			args = []string{view, path}
		}
		code := runWith(args, nil, &out, &errs, false)
		if want := map[bool]int{true: exitDataErr, false: 0}[view == "--check"]; code != want {
			t.Errorf("%s: exit %d, want %d", view, code, want)
		}
		for _, want := range wants {
			if !strings.Contains(out.String(), want) {
				t.Errorf("%s lacks %q:\n%s", view, want, out.String())
			}
		}
	}
}

// goBytes copies the bytes it is pointed at, any number of them: its length
// is never narrowed to a C int.
func TestGoBytes(t *testing.T) {
	src := []byte("cover bytes")
	got := goBytes(unsafe.Pointer(&src[0]), uint64(len(src)))
	src[0] = 'X'
	if string(got) != "cover bytes" {
		t.Errorf("got %q", got)
	}
	if got := goBytes(nil, 0); got == nil || len(got) != 0 {
		t.Errorf("empty: %#v", got)
	}
}
