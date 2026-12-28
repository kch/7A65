package main

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
)

// A region is the bytes of one tag, where the file holds it.
type region struct {
	Offset int64
	Bytes  []byte
}

// maxStacked bounds how many ID3v2 tags in a row are read from the start of
// a file, so a file of repeated headers cannot loop for long. maxTail does the
// same for the tags peeled off the end.
const (
	maxStacked = 16
	maxTail    = 16
)

// maxLyrics1 is the longest Lyrics3v1 tag: 11 bytes of "LYRICSBEGIN", 5100 of
// lyrics and 9 of "LYRICSEND".
const maxLyrics1 = 11 + 5100 + 9

// maxBlocks and maxMetadata bound the walk over FLAC metadata blocks, so a
// damaged file cannot loop for long or pull its audio into memory.
const (
	maxBlocks   = 4096
	maxMetadata = 64 << 20
)

// findRegions locates every tag region in a file: ID3v2 tags stacked at the
// start, an APEv2 tag with a header or a FLAC metadata section after them,
// from the end ID3v1, Enhanced TAG, and in any order appended ID3v2.4, APE
// and Lyrics3 tags, and in an MP4 file its moov box.
// It only reads.
func findRegions(f io.ReaderAt, size int64) (regions []region, notes []string, err error) {
	at := func(off int64, n int64) ([]byte, error) {
		if off < 0 || n < 0 || off+n > size {
			return nil, io.ErrUnexpectedEOF
		}
		b := make([]byte, n)
		_, err := f.ReadAt(b, off)
		if err == io.EOF {
			err = nil
		}
		return b, err
	}

	var off int64
	for i := 0; i < maxStacked && off+10 <= size; i++ {
		h, err := at(off, 10)
		if err != nil {
			return nil, nil, err
		}
		if string(h[:3]) != "ID3" || h[3] == 0xFF || h[4] == 0xFF || !syncsafeOK(h[6:10]) {
			break
		}
		n := 10 + syncsafe(h[6:10])
		if h[3] == 4 && h[5]&0x10 != 0 {
			n += 10
		}
		if off+n > size {
			notes = append(notes, fmt.Sprintf("ID3v2 tag at %d runs past the end of the file", off))
			n = size - off
		}
		b, err := at(off, n)
		if err != nil {
			return nil, nil, err
		}
		regions = append(regions, region{off, b})
		off += n
	}
	if off+apeBlock <= size {
		h, err := at(off, apeBlock)
		if err != nil {
			return nil, nil, err
		}
		if string(h[:8]) == "APETAGEX" && binary.LittleEndian.Uint32(h[20:24])&apeIsHeader != 0 {
			// The size covers the items and the footer, not this header.
			n := apeBlock + int64(binary.LittleEndian.Uint32(h[12:16]))
			if off+n > size {
				notes = append(notes, fmt.Sprintf("APE tag at %d runs past the end of the file", off))
				n = size - off
			}
			if n > maxMetadata {
				notes = append(notes, fmt.Sprintf("APE tag at %d is over %d MB, cut there", off, maxMetadata>>20))
				n = maxMetadata
			}
			b, err := at(off, n)
			if err != nil {
				return nil, nil, err
			}
			regions = append(regions, region{off, b})
			off += n
		}
	}
	if off+4 <= size {
		magic, err := at(off, 4)
		if err != nil {
			return nil, nil, err
		}
		if string(magic) == "fLaC" {
			n, note, err := flacLength(at, off, size)
			if err != nil {
				return nil, nil, err
			}
			if note != "" {
				notes = append(notes, note)
			}
			b, err := at(off, n)
			if err != nil {
				return nil, nil, err
			}
			regions = append(regions, region{off, b})
			off += n
		}
	}
	startEnd := off

	end := size
	var tail []region // last in the file first

	// take adds the bytes from start to end as a region.
	take := func(start int64) (bool, error) {
		b, err := at(start, end-start)
		if err != nil {
			return false, err
		}
		tail = append(tail, region{start, b})
		end = start
		return true, nil
	}
	// last returns the n bytes before end, or nil when they are not all
	// after the tags at the start.
	last := func(n int64) ([]byte, error) {
		if end-n < startEnd {
			return nil, nil
		}
		return at(end-n, n)
	}
	// starts reports whether the bytes at start begin with magic.
	starts := func(start int64, magic string) (bool, error) {
		if start < startEnd || start+int64(len(magic)) > end {
			return false, nil
		}
		b, err := at(start, int64(len(magic)))
		return err == nil && string(b) == magic, err
	}

	id3v1 := func() (bool, error) {
		b, err := last(128)
		if b == nil || string(b[:3]) != "TAG" {
			return false, err
		}
		// An APE tag of just the wrong length has "TAG" 128 bytes from its
		// end, inside its own "APETAGEX" header.
		if inAPE, err := starts(end-131, "APETAGEX"); inAPE || err != nil {
			return false, err
		}
		if ok, err := take(end - 128); !ok {
			return false, err
		}
		if e, err := last(227); e == nil || string(e[:4]) != "TAG+" {
			return true, err
		}
		return take(end - 227)
	}
	lyrics3v2 := func() (bool, error) {
		b, err := last(15)
		if b == nil || string(b[6:]) != "LYRICS200" {
			return false, err
		}
		// The size counts from "LYRICSBEGIN" to the size itself.
		n, perr := strconv.ParseUint(string(b[:6]), 10, 32)
		if perr != nil {
			return false, nil
		}
		start := end - 15 - int64(n)
		if ok, err := starts(start, "LYRICSBEGIN"); !ok {
			return false, err
		}
		return take(start)
	}
	lyrics3v1 := func() (bool, error) {
		if b, err := last(9); b == nil || string(b) != "LYRICSEND" {
			return false, err
		}
		n := min(end-startEnd, maxLyrics1)
		b, err := at(end-n, n)
		if err != nil {
			return false, err
		}
		i := bytes.LastIndex(b, []byte("LYRICSBEGIN"))
		if i < 0 {
			return false, nil
		}
		return take(end - n + int64(i))
	}
	ape := func() (bool, error) {
		b, err := last(apeBlock)
		if b == nil || string(b[:8]) != "APETAGEX" {
			return false, err
		}
		flags := binary.LittleEndian.Uint32(b[20:24])
		if flags&apeIsHeader != 0 {
			return false, nil
		}
		n := int64(binary.LittleEndian.Uint32(b[12:16]))
		start := end - n
		if n < apeBlock || start < startEnd {
			notes = append(notes, fmt.Sprintf("APE footer at %d gives an impossible size, not read", end-apeBlock))
			end -= apeBlock
			return true, nil
		}
		if n > maxMetadata {
			notes = append(notes, fmt.Sprintf("APE tag ending at %d is over %d MB, not read", end, maxMetadata>>20))
			end -= apeBlock
			return true, nil
		}
		if flags&apeHasHeader != 0 {
			ok, err := starts(start-apeBlock, "APETAGEX")
			if err != nil {
				return false, err
			}
			if ok {
				start -= apeBlock
			}
		}
		return take(start)
	}
	appended := func() (bool, error) {
		b, err := last(10)
		if b == nil || string(b[:3]) != "3DI" || !syncsafeOK(b[6:10]) {
			return false, err
		}
		start := end - 20 - syncsafe(b[6:10])
		if ok, err := starts(start, "ID3"); !ok {
			return false, err
		}
		return take(start)
	}

	// ID3v1 is looked for first, and once more behind an APE or Lyrics3 tag
	// that a writer added after it.
	seenV1 := false
	for i := 0; i < maxTail; i++ {
		found := false
		if !seenV1 {
			if found, err = id3v1(); err != nil {
				return nil, nil, err
			}
			seenV1 = found
		}
		for _, peel := range []func() (bool, error){lyrics3v2, lyrics3v1, ape, appended} {
			if found {
				break
			}
			if found, err = peel(); err != nil {
				return nil, nil, err
			}
		}
		if !found {
			break
		}
	}
	if startEnd+8 <= size {
		h, err := at(startEnd, 8)
		if err != nil {
			return nil, nil, err
		}
		if string(h[4:8]) == "ftyp" {
			tailAt := end
			moov, tailOK, mp4Notes, err := findMoov(at, startEnd, size, tailAt)
			if err != nil {
				return nil, nil, err
			}
			notes = append(notes, mp4Notes...)
			if moov != nil {
				regions = append(regions, *moov)
			}
			if !tailOK {
				tail = nil
			}
		}
	}
	for i := len(tail) - 1; i >= 0; i-- {
		regions = append(regions, tail[i])
	}
	return regions, notes, nil
}

// An APE header or footer, and the flags that tell them apart.
const (
	apeBlock     = 32
	apeHasHeader = 1 << 31
	apeIsHeader  = 1 << 29
)

func syncsafe(b []byte) int64 {
	return int64(b[0]&0x7F)<<21 | int64(b[1]&0x7F)<<14 | int64(b[2]&0x7F)<<7 | int64(b[3]&0x7F)
}

// syncsafeOK reports whether all four bytes have their top bit clear, as a
// real ID3v2 size does.
func syncsafeOK(b []byte) bool {
	return b[0]|b[1]|b[2]|b[3] < 0x80
}

// readFile finds and parses every tag in one file.
func readFile(path string) FileResult { return readFileWith(path, false) }

// readFileWith reads every tag in a file, and also the first tag's cover image
// when cover is set.
func readFileWith(path string, cover bool) FileResult {
	res := FileResult{Path: path, Tags: []Tag{}}
	// Stat before opening: opening a FIFO blocks until a writer appears.
	if st, err := os.Stat(path); err != nil {
		res.Error = err.Error()
		return res
	} else if !st.Mode().IsRegular() {
		res.Error = "not a regular file"
		return res
	}
	f, err := os.Open(path)
	if err != nil {
		res.Error = err.Error()
		return res
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		res.Error = err.Error()
		return res
	}
	if !st.Mode().IsRegular() {
		res.Error = "not a regular file"
		return res
	}
	res.Size = st.Size()
	regions, notes, err := findRegions(f, st.Size())
	if err != nil {
		res.Error = err.Error()
		return res
	}
	res.Notes = notes
	for _, r := range regions {
		t, err := decodeTag(r.Offset, parseRegion(r.Bytes))
		if err != nil {
			res.Error = err.Error()
			return res
		}
		res.Tags = append(res.Tags, t)
	}
	if cover && len(res.Tags) > 0 {
		// The cover comes from the tag the brief view speaks for when it has
		// one, else from the first tag that does.
		pick := slices.IndexFunc(res.Tags, func(t Tag) bool { return t.Offset == mainTag(res.Tags).Offset && t.Clean.Pictures > 0 })
		if pick < 0 {
			pick = slices.IndexFunc(res.Tags, func(t Tag) bool { return t.Clean.Pictures > 0 })
		}
		if pick >= 0 {
			res.Cover = coverOf(regions[pick].Bytes)
		}
	}
	return res
}

// flacLength is how many bytes the FLAC metadata section at off takes, from
// "fLaC" through the block marked last, reading only the block headers. Block
// type 127 is invalid and is what an audio frame looks like, so the walk ends
// with its header.
func flacLength(at func(off, n int64) ([]byte, error), off, size int64) (n int64, note string, err error) {
	pos := off + 4
	for range maxBlocks {
		if pos+4 > size {
			break
		}
		h, err := at(pos, 4)
		if err != nil {
			return 0, "", err
		}
		pos += 4
		if h[0]&0x7F == 127 {
			return pos - off, "", nil
		}
		length := int64(h[1])<<16 | int64(h[2])<<8 | int64(h[3])
		if pos+length > size {
			return min(size-off, maxMetadata), fmt.Sprintf("FLAC metadata at %d runs past the end of the file", off), nil
		}
		pos += length
		if pos-off > maxMetadata {
			return maxMetadata, fmt.Sprintf("FLAC metadata at %d is over %d MB, cut there", off, maxMetadata>>20), nil
		}
		if h[0]&0x80 != 0 {
			return pos - off, "", nil
		}
	}
	return pos - off, fmt.Sprintf("FLAC metadata at %d has no last block", off), nil
}

// maxMoov bounds the moov box read into memory. Apart from sample tables a
// moov box is small; one past this is no tag container worth reading.
const maxMoov = 64 << 20

// maxBoxes bounds the top-level MP4 boxes walked, so a file of tiny boxes
// can't make the walk read millions of headers.
const maxBoxes = 100000

// findMoov walks an MP4 file's top-level boxes from start by their headers
// alone, so mdat is never read, and returns the first moov box. tailAt is
// where the tags found at the end of the file start (size when none): a walk
// that stops there has met those tags, while one that runs past it found
// audio that only looked like a tag, and tailOK is false.
func findMoov(at func(int64, int64) ([]byte, error), start, size, tailAt int64) (moov *region, tailOK bool, notes []string, err error) {
	off := start
	moovs := 0
	for boxes := 0; off+8 <= size; boxes++ {
		if boxes == maxBoxes {
			notes = append(notes, fmt.Sprintf("over %d top-level MP4 boxes; the rest not read", maxBoxes))
			break
		}
		h, err := at(off, 8)
		if err != nil {
			return nil, false, nil, err
		}
		kind := string(h[4:8])
		n, header := int64(binary.BigEndian.Uint32(h[:4])), int64(8)
		switch n {
		case 1:
			if off+16 > size {
				n = -1
				break
			}
			x, err := at(off+8, 8)
			if err != nil {
				return nil, false, nil, err
			}
			n, header = -1, 16
			if big := binary.BigEndian.Uint64(x); big <= uint64(size-off) {
				n = int64(big)
			}
		case 0:
			// Runs to the end of the file, before any tags appended there.
			n = max(tailAt-off, 0)
		}
		if n < header || n > size-off {
			if off != tailAt {
				notes = append(notes, fmt.Sprintf("MP4 box %q at %d has a broken size; boxes after it not read", kind, off))
			}
			break
		}
		if kind == "moov" {
			moovs++
			switch {
			case moovs > 1:
				notes = append(notes, fmt.Sprintf("another moov box at %d, not read", off))
			case n > maxMoov:
				notes = append(notes, fmt.Sprintf("moov box at %d is %d bytes, too large to read", off, n))
			default:
				b, err := at(off, n)
				if err != nil {
					return nil, false, nil, err
				}
				moov = &region{off, b}
			}
		}
		off += n
	}
	if moovs == 0 {
		notes = append(notes, "MP4 file with no moov box")
	}
	return moov, off <= tailAt, notes, nil
}
