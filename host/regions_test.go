package main

import (
	"bytes"
	"encoding/json"
	"testing"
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
