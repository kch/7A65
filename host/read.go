package main

import (
	"cmp"
	"fmt"
	"os"
	"slices"

	"github.com/kch/7A65/regions"
)

// readFile finds and parses every tag in one file.
func readFile(path string) FileResult { return readFileWith(path, false, false) }

// readFileWith reads every tag in a file, and also the first tag's cover image
// when cover is set. With deep set it also reads the whole file for ID3v2
// tags in the middle, as joined files have.
func readFileWith(path string, cover, deep bool) FileResult {
	res := FileResult{Path: path, Tags: []Tag{}}
	// Stat before opening: opening a FIFO blocks until a writer appears.
	if st, err := os.Stat(path); err != nil {
		res.Error = err.Error()
		res.exit = exitNoInput
		return res
	} else if !st.Mode().IsRegular() {
		res.Error = "not a regular file"
		res.exit = exitNoInput
		return res
	}
	f, err := os.Open(path)
	if err != nil {
		res.Error = err.Error()
		res.exit = exitNoInput
		return res
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		res.Error = err.Error()
		res.exit = exitIOErr
		return res
	}
	if !st.Mode().IsRegular() {
		res.Error = "not a regular file"
		res.exit = exitNoInput
		return res
	}
	res.Size = st.Size()
	layout, err := regions.Scan(f, st.Size(), !cover)
	if err != nil {
		res.Error = err.Error()
		res.exit = exitIOErr
		return res
	}
	found := layout.Regions
	res.Notes = layout.Notes
	if deep {
		mid, err := regions.MidTags(f, st.Size(), found)
		if err != nil {
			res.Error = err.Error()
			res.exit = exitIOErr
			return res
		}
		for _, r := range mid {
			res.Notes = append(res.Notes, fmt.Sprintf("ID3v2 tag in the middle of the file at %d", r.Offset))
		}
		found = append(found, mid...)
		slices.SortFunc(found, func(a, b regions.Region) int { return cmp.Compare(a.Offset, b.Offset) })
	}
	audio, err := readAudio(f, layout, found, deep)
	if err != nil {
		res.Error = err.Error()
		res.exit = exitIOErr
		return res
	}
	if res.Audio, err = decodeAudio(audio); err != nil {
		res.Error = err.Error()
		res.exit = exitSoftware
		return res
	}
	for _, r := range found {
		t, err := decodeTag(r.Offset, parseRegion(r.Bytes))
		if err != nil {
			res.Error = err.Error()
			res.exit = exitSoftware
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
			res.Cover = coverOf(found[pick].Bytes)
		}
	}
	return res
}
