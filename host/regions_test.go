package main

import (
	"bytes"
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
