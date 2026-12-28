package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"strconv"
)

// A region is the bytes of one tag, where the file holds it.
type region struct {
	Offset int64
	Bytes  []byte
}

// maxStacked bounds how many ID3v2 tags in a row are read from the start of
// a file, so a file of repeated headers cannot loop for long.
const maxStacked = 16

// findRegions locates every ID3 tag in a file: ID3v2 tags stacked at the
// start, then from the end ID3v1, Enhanced TAG, an appended ID3v2.4 tag, and
// the other end-of-file tags it steps over to reach one (APEv2, Lyrics3v2).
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
	startEnd := off

	end := size
	var tail []region
	if end-128 >= startEnd {
		b, err := at(end-128, 128)
		if err != nil {
			return nil, nil, err
		}
		if string(b[:3]) == "TAG" {
			tail = append(tail, region{end - 128, b})
			end -= 128
			if end-227 >= startEnd {
				e, err := at(end-227, 227)
				if err != nil {
					return nil, nil, err
				}
				if string(e[:4]) == "TAG+" {
					tail = append(tail, region{end - 227, e})
					end -= 227
				}
			}
		}
	}
	if end-15 >= startEnd {
		b, err := at(end-15, 15)
		if err != nil {
			return nil, nil, err
		}
		if string(b[6:]) == "LYRICS200" {
			if n, perr := strconv.Atoi(string(b[:6])); perr == nil && end-15-int64(n) >= startEnd {
				notes = append(notes, fmt.Sprintf("Lyrics3v2 tag at %d, not read", end-15-int64(n)))
				end -= 15 + int64(n)
			}
		}
	}
	if end-32 >= startEnd {
		b, err := at(end-32, 32)
		if err != nil {
			return nil, nil, err
		}
		if string(b[:8]) == "APETAGEX" {
			n := int64(binary.LittleEndian.Uint32(b[12:16]))
			if binary.LittleEndian.Uint32(b[20:24])&(1<<31) != 0 {
				n += 32
			}
			if end-n >= startEnd {
				notes = append(notes, fmt.Sprintf("APEv2 tag at %d, not read", end-n))
				end -= n
			}
		}
	}
	if end-10 >= startEnd {
		b, err := at(end-10, 10)
		if err != nil {
			return nil, nil, err
		}
		if string(b[:3]) == "3DI" && syncsafeOK(b[6:10]) {
			start := end - 20 - syncsafe(b[6:10])
			if start >= startEnd {
				h, err := at(start, 3)
				if err != nil {
					return nil, nil, err
				}
				if string(h) == "ID3" {
					r, err := at(start, end-start)
					if err != nil {
						return nil, nil, err
					}
					tail = append(tail, region{start, r})
				}
			}
		}
	}
	for i := len(tail) - 1; i >= 0; i-- {
		regions = append(regions, tail[i])
	}
	return regions, notes, nil
}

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

// readFileWith reads every tag in a file, and also the first ID3v2 cover image
// when cover is set.
func readFileWith(path string, cover bool) FileResult {
	res := FileResult{Path: path, Tags: []Tag{}}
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
	if st.IsDir() {
		res.Error = "is a directory"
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
		if cover && res.Cover == nil && t.Kind == "id3v2" && t.Clean.Pictures > 0 {
			res.Cover = coverOf(r.Bytes)
		}
	}
	return res
}
