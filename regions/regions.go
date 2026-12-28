// Package regions finds where the tags sit in a music file: ID3v2 tags
// stacked at the start, after a gap or appended at the end, APE, Lyrics3
// v1 and v2, ID3v1, Enhanced TAG, FLAC metadata and an MP4 moov box, and
// ID3v2 tags in the middle of a file. It only reads, and it never prints
// or exits: a caller gets the regions, notes on odd layouts, and errors.
package regions

import (
	"bytes"
	"encoding/binary"
	"fmt"
	"io"
	"slices"
	"strconv"
)

// A Region is the bytes of one tag, where the file holds it.
type Region struct {
	Offset int64
	Bytes  []byte
	Kind   Kind
}

// End is the offset just past the region.
func (r Region) End() int64 { return r.Offset + int64(len(r.Bytes)) }

// Kind is the format of the tag a region holds.
type Kind int

// The kinds of region. An ID3v2 region is a tag found at the start, after
// a gap, appended at the end or in the middle; which one follows from its
// offset and from MidTags.
const (
	ID3v2       Kind = iota + 1
	ID3v1            // the 128-byte tag at the end
	EnhancedTAG      // the 227-byte "TAG+" tag before an ID3v1 tag
	APE              // APEv1 or APEv2, with its header when it has one
	Lyrics3v1
	Lyrics3v2
	FLAC // "fLaC" and every metadata block after it
	MP4  // the moov box, sample tables included
)

// String is the kind's name.
func (k Kind) String() string {
	switch k {
	case ID3v2:
		return "ID3v2"
	case ID3v1:
		return "ID3v1"
	case EnhancedTAG:
		return "Enhanced TAG"
	case APE:
		return "APE"
	case Lyrics3v1:
		return "Lyrics3v1"
	case Lyrics3v2:
		return "Lyrics3v2"
	case FLAC:
		return "FLAC metadata"
	case MP4:
		return "MP4 moov"
	}
	return fmt.Sprintf("Kind(%d)", int(k))
}

// maxStacked bounds how many ID3v2 tags in a row are read from the start of
// a file, so a file of repeated headers cannot loop for long. maxTail does the
// same for the tags peeled off the end.
const (
	maxStacked = 16
	maxTail    = 16
)

// The ID3v2 tag header, which a footer mirrors, and its flag bits (ID3v2
// section 3.1). extSizeLen is the extended header's size field. frameHeader
// is an ID3v2.3 or 2.4 frame header: ID, size and two flag bytes.
const (
	id3Header   = 10
	frameHeader = 10
	id3Unsync   = 0x80
	id3Extended = 0x40
	id3Footer   = 0x10
	extSizeLen  = 4
)

// The frame header's format flag bits, the ones that put something before a
// frame's data or change how it is stored: ID3v2.3 section 3.3.1, ID3v2.4
// section 4.1.2.
const (
	v23Compressed = 0x80
	v23Encrypted  = 0x40
	v23Grouped    = 0x20
	v23Format     = v23Compressed | v23Encrypted | v23Grouped

	v24Grouped     = 0x40
	v24Compressed  = 0x08
	v24Encrypted   = 0x04
	v24Unsync      = 0x02
	v24LengthGiven = 0x01
	v24Format      = v24Grouped | v24Compressed | v24Encrypted | v24Unsync | v24LengthGiven
)

// The sizes of the two fixed tags at a file's end: ID3v1, and the Enhanced
// TAG that may sit before it.
const (
	id3v1Size    = 128
	enhancedSize = 227
)

// maxLyrics1 is the longest Lyrics3v1 tag: 11 bytes of "LYRICSBEGIN", 5100 of
// lyrics and 9 of "LYRICSEND".
const maxLyrics1 = 11 + 5100 + 9

// A Lyrics3v2 tag ends with its size in digits and "LYRICS200".
const (
	lyrics3SizeLen = 6
	lyrics3Footer  = lyrics3SizeLen + len("LYRICS200")
)

// A FLAC metadata block header (RFC 9639 section 8.1): the last-block bit and
// the type in one byte, then a 24-bit length.
const (
	flacHeader      = 4
	flacLastBlock   = 0x80
	flacTypeMask    = 0x7F
	flacInvalidType = 127
)

// The lengths of an MP4 box header, without and with a 64-bit size (ISO
// 14496-12 section 4.2).
const (
	boxHeader      = 8
	largeBoxHeader = 16
)

// maxBlocks bounds the walk over FLAC metadata blocks, so a damaged file
// cannot loop for long, and maxMetadata what is read of APE and FLAC
// metadata, so it cannot pull the audio into memory.
const (
	maxBlocks   = 4096
	maxMetadata = 64 << 20
)

// Find locates every tag region in a file: ID3v2 tags stacked at the
// start, an APEv2 tag with a header or a FLAC metadata section after them,
// from the end ID3v1, Enhanced TAG, and in any order appended ID3v2.4, APE
// and Lyrics3 tags, and in an MP4 file its moov box.
// It only reads.
func Find(f io.ReaderAt, size int64) (regions []Region, notes []string, err error) {
	return FindWith(f, size, false)
}

// FindWith is Find, leaving picture data in ID3v2 tags unread
// when skipPictures is set.
func FindWith(f io.ReaderAt, size int64, skipPictures bool) (regions []Region, notes []string, err error) {
	l, err := Scan(f, size, skipPictures)
	return l.Regions, l.Notes, err
}

// A Span is a run of a file's bytes, from Start up to End.
type Span struct{ Start, End int64 }

// Len is how many bytes the span holds.
func (s Span) Len() int64 { return s.End - s.Start }

// Layout is what Scan finds in a file: its tag regions, notes on odd
// layouts, the span between the tags found at its start (ID3v2, APE, FLAC
// metadata) and those found at its end, the HeadLen bytes from the start
// of that span, which run past its end when it is shorter, into the tags
// at the end, and whether the file is MP4 (an ftyp box first). In an MP3
// or FLAC file the span is the audio; in an MP4 file it holds the boxes,
// and the audio is what its moov box says, or unknown without one.
type Layout struct {
	Regions []Region
	Notes   []string
	Between Span
	Head    []byte
	MP4     bool
}

// HeadLen is how much of the span between the tags Scan reads: room for an
// MP3's first frame and the next one's header, with some junk before them.
// It is read right after the tags at the start, and Scan reads the start
// of that span anyway, so it costs next to nothing; more would.
const HeadLen = 4 << 10

// Scan is FindWith, also saying where the tags at either end leave off.
func Scan(f io.ReaderAt, size int64, skipPictures bool) (Layout, error) {
	var regions []Region
	var notes []string
	var err error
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
	// The note for the last tag found after a gap, -1 when there is none,
	// and where that tag starts.
	gapNote, gapStart := -1, int64(0)
	for i := 0; i < maxStacked && off+id3Header <= size; i++ {
		h, err := at(off, id3Header)
		if err != nil {
			return Layout{}, err
		}
		if string(h[:3]) != "ID3" || h[3] == 0xFF || h[4] == 0xFF || !syncsafeOK(h[6:10]) {
			break
		}
		n := id3Header + syncsafe(h[6:10])
		if h[3] == 4 && h[5]&id3Footer != 0 {
			n += id3Header
		}
		if off+n > size {
			notes = append(notes, fmt.Sprintf("ID3v2 tag at %d runs past the end of the file", off))
			n = size - off
		}
		read := at
		if skipPictures {
			read = func(o, n int64) ([]byte, error) { return sparseID3(at, o, n) }
		}
		b, err := read(off, n)
		if err != nil {
			return Layout{}, err
		}
		regions = append(regions, Region{off, b, ID3v2})
		off += n
		if i+1 < maxStacked && len(regions) > 0 {
			if gap, err := gapToTag(at, off, size); err != nil {
				return Layout{}, err
			} else if gap > 0 {
				gapNote, gapStart = len(notes), off+gap
				notes = append(notes, fmt.Sprintf("ID3v2 tag at %d follows %d bytes after the previous one", off+gap, gap))
				off += gap
			}
		}
	}
	if off+apeBlock <= size {
		h, err := at(off, apeBlock)
		if err != nil {
			return Layout{}, err
		}
		if string(h[:8]) == "APETAGEX" && binary.LittleEndian.Uint32(h[apeFlagsAt:])&apeIsHeader != 0 {
			// The size covers the items and the footer, not this header.
			n := apeBlock + int64(binary.LittleEndian.Uint32(h[apeSizeAt:]))
			if off+n > size {
				notes = append(notes, fmt.Sprintf("APE tag at %d runs past the end of the file", off))
				n = size - off
			}
			read := n
			if n > maxMetadata {
				notes = append(notes, fmt.Sprintf("APE tag at %d is over %d MB, cut there", off, maxMetadata>>20))
				read = maxMetadata
			}
			b, err := at(off, read)
			if err != nil {
				return Layout{}, err
			}
			regions = append(regions, Region{off, b, APE})
			// The audio starts where the tag ends, past what was read of it.
			off += n
		}
	}
	if off+4 <= size {
		magic, err := at(off, 4)
		if err != nil {
			return Layout{}, err
		}
		if string(magic) == "fLaC" {
			n, note, err := flacLength(at, off, size)
			if err != nil {
				return Layout{}, err
			}
			if note != "" {
				notes = append(notes, note)
			}
			b, err := at(off, min(n, maxMetadata))
			if err != nil {
				return Layout{}, err
			}
			regions = append(regions, Region{off, b, FLAC})
			// The audio starts where the metadata ends, past what was read
			// of it.
			off += n
		}
	}
	startEnd := off
	head, err := at(startEnd, min(HeadLen, size-startEnd))
	if err != nil {
		return Layout{}, err
	}

	end := size
	var tail []Region // last in the file first

	// take adds the bytes from start to end as a region of the given kind.
	take := func(start int64, kind Kind) (bool, error) {
		b, err := at(start, end-start)
		if err != nil {
			return false, err
		}
		tail = append(tail, Region{start, b, kind})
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
		b, err := last(id3v1Size)
		if b == nil || string(b[:3]) != "TAG" {
			return false, err
		}
		// An APE tag of just the wrong length has "TAG" id3v1Size bytes from
		// its end, inside its own "APETAGEX" header, 3 bytes in.
		if inAPE, err := starts(end-id3v1Size-3, "APETAGEX"); inAPE || err != nil {
			return false, err
		}
		if ok, err := take(end-id3v1Size, ID3v1); !ok {
			return false, err
		}
		if e, err := last(enhancedSize); e == nil || string(e[:4]) != "TAG+" {
			return true, err
		}
		return take(end-enhancedSize, EnhancedTAG)
	}
	lyrics3v2 := func() (bool, error) {
		b, err := last(int64(lyrics3Footer))
		if b == nil || string(b[lyrics3SizeLen:]) != "LYRICS200" {
			return false, err
		}
		// The size counts from "LYRICSBEGIN" to the size itself.
		n, perr := strconv.ParseUint(string(b[:lyrics3SizeLen]), 10, 32)
		if perr != nil {
			return false, nil
		}
		start := end - int64(lyrics3Footer) - int64(n)
		if ok, err := starts(start, "LYRICSBEGIN"); !ok {
			return false, err
		}
		return take(start, Lyrics3v2)
	}
	lyrics3v1 := func() (bool, error) {
		if b, err := last(int64(len("LYRICSEND"))); b == nil || string(b) != "LYRICSEND" {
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
		return take(end-n+int64(i), Lyrics3v1)
	}
	ape := func() (bool, error) {
		b, err := last(apeBlock)
		if b == nil || string(b[:8]) != "APETAGEX" {
			return false, err
		}
		flags := binary.LittleEndian.Uint32(b[apeFlagsAt:])
		if flags&apeIsHeader != 0 {
			return false, nil
		}
		n := int64(binary.LittleEndian.Uint32(b[apeSizeAt:]))
		start := end - n
		if n < apeBlock || start < startEnd {
			notes = append(notes, fmt.Sprintf("APE footer at %d gives an impossible size, not read", end-apeBlock))
			end -= apeBlock
			return true, nil
		}
		if n > maxMetadata {
			notes = append(notes, fmt.Sprintf("APE tag ending at %d is over %d MB, not read", end, maxMetadata>>20))
			// The audio ends where the tag starts, though it isn't read.
			end = start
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
		return take(start, APE)
	}
	appended := func() (bool, error) {
		b, err := last(id3Header)
		if b == nil || string(b[:3]) != "3DI" || !syncsafeOK(b[6:10]) {
			return false, err
		}
		start := end - 2*id3Header - syncsafe(b[6:10])
		if ok, err := starts(start, "ID3"); !ok {
			return false, err
		}
		return take(start, ID3v2)
	}

	// ID3v1 is looked for first, and once more behind an APE or Lyrics3 tag
	// that a writer added after it.
	seenV1 := false
	for i := 0; i < maxTail; i++ {
		found := false
		if !seenV1 {
			if found, err = id3v1(); err != nil {
				return Layout{}, err
			}
			seenV1 = found
		}
		for _, peel := range []func() (bool, error){lyrics3v2, lyrics3v1, ape, appended} {
			if found {
				break
			}
			if found, err = peel(); err != nil {
				return Layout{}, err
			}
		}
		if !found {
			break
		}
	}
	// An ID3v2.3 tag appended at the end has no footer pointing at it: look
	// for a header whose size ends exactly where the end tags begin.
	if start, err := tagEndingAt(at, startEnd, end); err != nil {
		return Layout{}, err
	} else if start >= 0 {
		b, err := at(start, end-start)
		if err != nil {
			return Layout{}, err
		}
		tail = append(tail, Region{start, b, ID3v2})
		end = start
	}
	// A tag after a gap that ends where the end tags begin was appended at
	// the end of a short file, which is where tags belong: no note.
	if gapNote >= 0 {
		k := slices.IndexFunc(regions, func(r Region) bool { return r.Offset == gapStart })
		if k >= 0 && gapStart+int64(len(regions[k].Bytes)) == end {
			notes = slices.Delete(notes, gapNote, gapNote+1)
		}
	}
	mp4 := false
	if startEnd+boxHeader <= size {
		h, err := at(startEnd, boxHeader)
		if err != nil {
			return Layout{}, err
		}
		if mp4 = string(h[4:8]) == "ftyp"; mp4 {
			tailAt := end
			moov, tailOK, mp4Notes, err := findMoov(at, startEnd, size, tailAt)
			if err != nil {
				return Layout{}, err
			}
			notes = append(notes, mp4Notes...)
			if moov != nil {
				regions = append(regions, *moov)
			}
			if !tailOK {
				tail, end = nil, size
			}
		}
	}
	for i := len(tail) - 1; i >= 0; i-- {
		regions = append(regions, tail[i])
	}
	return Layout{regions, notes, Span{startEnd, max(end, startEnd)}, head, mp4}, nil
}

// An APE header or footer, where its size and flags sit, and the flags that
// tell the two apart.
const (
	apeBlock     = 32
	apeSizeAt    = 12
	apeFlagsAt   = 20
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

// flacLength is how many bytes the FLAC metadata section at off takes, from
// "fLaC" through the block marked last, reading only the block headers. Block
// type 127 is invalid and is what an audio frame looks like, so the walk ends
// with its header.
func flacLength(at func(off, n int64) ([]byte, error), off, size int64) (n int64, note string, err error) {
	pos := off + 4
	for range maxBlocks {
		if pos+flacHeader > size {
			break
		}
		h, err := at(pos, flacHeader)
		if err != nil {
			return 0, "", err
		}
		pos += flacHeader
		if h[0]&flacTypeMask == flacInvalidType {
			return pos - off, "", nil
		}
		length := int64(h[1])<<16 | int64(h[2])<<8 | int64(h[3])
		if pos+length > size {
			return size - off, fmt.Sprintf("FLAC metadata at %d runs past the end of the file", off), nil
		}
		pos += length
		if h[0]&flacLastBlock != 0 {
			if pos-off > maxMetadata {
				return pos - off, fmt.Sprintf("FLAC metadata at %d is over %d MB, cut there", off, maxMetadata>>20), nil
			}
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
func findMoov(at func(int64, int64) ([]byte, error), start, size, tailAt int64) (moov *Region, tailOK bool, notes []string, err error) {
	off := start
	moovs := 0
	for boxes := 0; off+boxHeader <= size; boxes++ {
		if boxes == maxBoxes {
			notes = append(notes, fmt.Sprintf("over %d top-level MP4 boxes; the rest not read", maxBoxes))
			break
		}
		h, err := at(off, boxHeader)
		if err != nil {
			return nil, false, nil, err
		}
		kind := string(h[4:8])
		n, header := int64(binary.BigEndian.Uint32(h[:4])), int64(boxHeader)
		switch n {
		case 1:
			if off+largeBoxHeader > size {
				n = -1
				break
			}
			x, err := at(off+boxHeader, largeBoxHeader-boxHeader)
			if err != nil {
				return nil, false, nil, err
			}
			n, header = -1, largeBoxHeader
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
				moov = &Region{off, b, MP4}
			}
		}
		off += n
	}
	if moovs == 0 {
		notes = append(notes, "MP4 file with no moov box")
	}
	return moov, off <= tailAt, notes, nil
}

// maxGap is how far past a stacked ID3v2 tag the next one is looked for:
// some writers leave junk or padding past the size they declare.
const maxGap = 4096

// tagHeader reports whether h, ten bytes, is a plausible ID3v2 header, and
// the tag's whole length.
func tagHeader(h []byte) (int64, bool) {
	if len(h) < id3Header || string(h[:3]) != "ID3" || h[3] < 2 || h[3] > 4 || h[4] == 0xFF || !syncsafeOK(h[6:10]) {
		return 0, false
	}
	n := id3Header + syncsafe(h[6:10])
	if h[3] == 4 && h[5]&id3Footer != 0 {
		n += id3Header
	}
	return n, true
}

// gapToTag is how many bytes past off the next ID3v2 header starts, within
// maxGap, when off isn't one already; 0 when there is none.
func gapToTag(at func(int64, int64) ([]byte, error), off, size int64) (int64, error) {
	n := min(maxGap+id3Header, size-off)
	if n < id3Header {
		return 0, nil
	}
	b, err := at(off, n)
	if err != nil {
		return 0, err
	}
	if _, ok := tagHeader(b); ok {
		return 0, nil
	}
	for i := 1; i+id3Header <= len(b); i++ {
		// A tag with a footer, or one that runs to the end of the file, is an
		// appended tag in a short file, found from the end instead.
		length, ok := tagHeader(b[i:])
		if ok && b[i+5]&id3Footer == 0 && off+int64(i)+length < size {
			return int64(i), nil
		}
	}
	return 0, nil
}

// maxAppended bounds the search for an appended tag without a footer.
const maxAppended = 64 << 10

// tagEndingAt finds an ID3v2 header in the maxAppended bytes before end
// whose tag ends exactly at end, and not before floor; -1 when there is none.
func tagEndingAt(at func(int64, int64) ([]byte, error), floor, end int64) (int64, error) {
	from := max(floor, end-maxAppended)
	if end-from < id3Header {
		return -1, nil
	}
	b, err := at(from, end-from)
	if err != nil {
		return -1, err
	}
	for i := len(b) - id3Header; i >= 0; i-- {
		if length, ok := tagHeader(b[i:]); ok && from+int64(i)+length == end {
			return from + int64(i), nil
		}
	}
	return -1, nil
}

// maxMidTags bounds the tags a deep read adds.
const maxMidTags = 64

// MidTags reads the whole file for ID3v2 tags outside the regions already
// found. A header counts only when its size fits the file and a valid frame
// ID follows it, which random audio bytes rarely give. A tag found is
// skipped whole, so a header inside it is never read as a tag of its own,
// and one that would overlap a region already found is not taken: no two
// regions overlap.
func MidTags(f io.ReaderAt, size int64, found []Region) ([]Region, error) {
	overlaps := func(off, n int64) bool {
		return slices.ContainsFunc(found, func(r Region) bool { return off < r.Offset+int64(len(r.Bytes)) && r.Offset < off+n })
	}
	const chunk = 1 << 20
	// peek is a tag header and the frame header after it.
	const peek = id3Header + frameHeader
	var out []Region
	buf := make([]byte, chunk+peek)
	// next is where the scan goes on: past the last tag found.
	var next int64
	for base := int64(0); base < size && len(out) < maxMidTags; base += chunk {
		if next >= base+chunk {
			continue
		}
		n, err := f.ReadAt(buf[:min(int64(len(buf)), size-base)], base)
		if err != nil && err != io.EOF {
			return nil, err
		}
		b := buf[:n]
		for i := int(max(next-base, 0)); i+peek <= len(b) && i < chunk && len(out) < maxMidTags; i++ {
			if b[i] != 'I' || b[i+1] != 'D' || b[i+2] != '3' {
				continue
			}
			off := base + int64(i)
			length, ok := tagHeader(b[i:])
			if !ok || off+length > size || overlaps(off, length) || !frameIDAt(b[i+id3Header:], b[i+3]) {
				continue
			}
			tag := make([]byte, length)
			if _, err := f.ReadAt(tag, off); err != nil && err != io.EOF {
				return nil, err
			}
			out = append(out, Region{off, tag, ID3v2})
			next = off + length
			i = int(next-base) - 1
		}
	}
	return out, nil
}

// frameIDAt reports whether b starts with a frame ID of the given ID3v2
// version: 3 characters for 2.2, 4 for 2.3 and 2.4, capitals and digits.
func frameIDAt(b []byte, major byte) bool {
	n := 4
	if major == 2 {
		n = 3
	}
	if len(b) < n {
		return false
	}
	for _, c := range b[:n] {
		if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// maxFrames is the most frames the parser reads from one ID3v2 tag
// (Id3.max_frames), so a tag of millions of tiny frames isn't walked to the end.
const maxFrames = 4096

// pictureHead is how much of a picture frame a sparse read keeps: enough for
// its encoding, MIME type, picture type and description.
const pictureHead = 1024

// sparseID3 reads the ID3v2 tag of n bytes at off, except the image data of
// its picture frames past their first pictureHead bytes, which stays zero:
// frame sizes and positions are unchanged, so the parser reads the same
// frames, and pictures keep their sizes. Pictures are nine tenths of the tag
// bytes in a typical library.
//
// It walks the frames the way the parser does. An ID3v2.4 size with a high
// bit set was written as a plain integer; otherwise it's taken as syncsafe,
// which the parser also does when a frame or padding follows. Wherever the
// walk could part from the parser's (tag-level unsynchronization, a size
// byte with its high bit set, a header that isn't a frame where one should
// be, a picture stored unsynchronized or compressed), the whole tag is read.
func sparseID3(at func(int64, int64) ([]byte, error), off, n int64) ([]byte, error) {
	if n < id3Header {
		return at(off, n)
	}
	head, err := at(off, id3Header)
	if err != nil {
		return nil, err
	}
	major, flags := head[3], head[5]
	if major < 2 || major > 4 || flags&id3Unsync != 0 {
		return at(off, n)
	}
	buf := make([]byte, n)
	copy(buf, head)
	fill := func(from, to int64) error {
		if to <= from {
			return nil
		}
		b, err := at(off+from, to-from)
		copy(buf[from:], b)
		return err
	}
	end := min(n, id3Header+syncsafe(head[6:10]))
	idLen, hLen := int64(4), int64(frameHeader)
	if major == 2 {
		idLen, hLen = 3, 6
	}
	pos := int64(id3Header)
	if major >= 3 && flags&id3Extended != 0 {
		// An extended header's size field that doesn't fit in the tag leaves
		// the parser nothing to walk; the whole tag is its own answer.
		const sized = id3Header + extSizeLen
		if end < sized {
			return buf, fill(id3Header, n)
		}
		if err := fill(id3Header, sized); err != nil {
			return nil, err
		}
		// ID3v2.3's size leaves out the size field itself.
		ext := int64(binary.BigEndian.Uint32(buf[id3Header:sized])) + extSizeLen
		if major == 4 {
			ext = syncsafe(buf[id3Header:sized])
		}
		if id3Header+ext > end {
			return buf, fill(id3Header, n)
		}
		if err := fill(sized, id3Header+ext); err != nil {
			return nil, err
		}
		pos = id3Header + ext
	}
	for frames := 0; pos+hLen <= end; frames++ {
		// The parser reads no frame past maxFrames; the rest is read whole
		// rather than walked header by header.
		if frames == maxFrames {
			return buf, fill(pos, n)
		}
		if err := fill(pos, pos+hLen); err != nil {
			return nil, err
		}
		h := buf[pos : pos+hLen]
		if h[0] == 0 {
			break
		}
		if !frameIDAt(h, map[byte]byte{2: 2, 3: 3, 4: 4}[major]) {
			return buf, fill(id3Header, n)
		}
		var size int64
		switch major {
		case 2:
			size = int64(h[3])<<16 | int64(h[4])<<8 | int64(h[5])
		case 3:
			size = int64(binary.BigEndian.Uint32(h[4:8]))
		default:
			if !syncsafeOK(h[4:8]) {
				return buf, fill(id3Header, n)
			}
			size = syncsafe(h[4:8])
		}
		data := pos + hLen
		stop := min(data+size, end)
		id := string(h[:idLen])
		if id == "APIC" || id == "PIC" {
			// A compressed, encrypted, grouped or unsynchronized picture (or one with
			// a data length indicator) is read whole, since its data doesn't start
			// with its encoding byte as stored.
			plain := major == 2 || major == 3 && h[9]&v23Format == 0 || major == 4 && h[9]&v24Format == 0
			if plain {
				stop = min(stop, data+pictureHead)
			}
		}
		if err := fill(data, stop); err != nil {
			return nil, err
		}
		// Past the head the bytes stay zero, which the parser would read as a
		// terminator: a head that doesn't hold the whole MIME type and
		// description means reading the rest of the frame. So does a frame
		// that doesn't end the way an image does, since the parser looks for
		// what lies past the image's own end.
		if full := min(data+size, end); stop < full {
			tail := max(stop, full-imageTail)
			if err := fill(tail, full); err != nil {
				return nil, err
			}
			if !pictureHeadEnds(buf[data:stop], id == "PIC") || !endsLikeImage(buf[tail:full]) {
				if err := fill(stop, full); err != nil {
					return nil, err
				}
			}
		}
		pos = data + size
	}
	return buf, fill(end, n)
}

// pictureHeadEnds reports whether head, the start of a picture frame's data,
// holds the terminators of its MIME type and its description where the
// parser looks for them. An ID3v2.2 picture names its format in three bytes
// instead of a MIME type. In UTF-16 (encodings 1 and 2) the description ends
// with two NULs at an even offset from its start.
// imageTail is how many bytes at a picture frame's end the sparse read
// keeps, enough to hold an image's end marker.
const imageTail = 16

// JPEG's end-of-image marker and GIF's trailer byte.
const (
	jpegEnd    = "\xFF\xD9"
	gifTrailer = ";"
)

// endsLikeImage reports whether a picture frame's last bytes are an image's
// end: JPEG's end-of-image marker, PNG's IEND chunk with its checksum, or
// GIF's trailer.
func endsLikeImage(tail []byte) bool {
	n := len(tail)
	switch {
	case bytes.HasSuffix(tail, []byte(jpegEnd)):
		return true
	case n >= 8 && string(tail[n-8:n-4]) == "IEND":
		return true
	}
	return bytes.HasSuffix(tail, []byte(gifTrailer))
}

func pictureHeadEnds(head []byte, v22 bool) bool {
	if len(head) == 0 {
		return false
	}
	desc := 5 // encoding, format, picture type
	if !v22 {
		i := bytes.IndexByte(head[1:], 0)
		if i < 0 {
			return false
		}
		desc = 1 + i + 2 // the MIME type's terminator, then the picture type
	}
	if desc > len(head) {
		return false
	}
	d := head[desc:]
	if enc := head[0]; enc != 1 && enc != 2 {
		return bytes.IndexByte(d, 0) >= 0
	}
	for i := 0; i+1 < len(d); i += 2 {
		if d[i] == 0 && d[i+1] == 0 {
			return true
		}
	}
	return false
}
