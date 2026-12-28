package main

import (
	"encoding/json"
	"fmt"
	"strconv"
)

// FileResult is everything read from one file. Each tag keeps the JSON the
// Roc parser produced, with the tag's offset in the file added, so the JSON
// output loses nothing the parser reported.
type FileResult struct {
	Path  string   `json:"path"`
	Size  int64    `json:"size"`
	Tags  []Tag    `json:"tags"`
	Notes []string `json:"notes,omitempty"`
	Error string   `json:"error,omitempty"`
	Cover []byte   `json:"-"` // the cover image, read only when asked for
	exit  int      // the BSD exit status the error calls for; 0 when read
}

// Exit statuses, the BSD sysexits values, the same on macOS and Linux.
const (
	exitOK       = 0
	exitUsage    = 64 // bad arguments
	exitNoInput  = 66 // a file can't be opened: missing, no permission, not a regular file
	exitSoftware = 70 // the parser misbehaved; a Roc crash also exits 70
	exitIOErr    = 74 // reading a file failed partway
)

// worse is the more serious of two exit statuses: a parser fault over a
// read error over a file that couldn't be opened.
func worse(a, b int) int {
	rank := map[int]int{exitOK: 0, exitNoInput: 1, exitIOErr: 2, exitSoftware: 3}
	if rank[b] > rank[a] {
		return b
	}
	return a
}

// Tag is one tag as the Roc parser describes it.
type Tag struct {
	Offset   int64    `json:"offset"`
	Kind     string   `json:"kind"`
	Version  string   `json:"version"`
	Size     int64    `json:"size"`
	Flags    []string `json:"flags"`
	Warnings []string `json:"warnings"`
	Clean    Clean    `json:"clean"`
	Frames   []Frame  `json:"frames"`

	raw json.RawMessage
}

// Clean is the tag's fields in one shape, whatever the tag's version.
type Clean struct {
	Title       *string  `json:"title"`
	Artist      *string  `json:"artist"`
	Album       *string  `json:"album"`
	AlbumArtist *string  `json:"album_artist"`
	Track       *uint64  `json:"track"`
	TrackTotal  *uint64  `json:"track_total"`
	Disc        *uint64  `json:"disc"`
	DiscTotal   *uint64  `json:"disc_total"`
	Date        *string  `json:"date"`
	Year        *uint64  `json:"year"`
	Genres      []string `json:"genres"`
	Comment     *string  `json:"comment"`
	BPM         *string  `json:"bpm"`
	Key         *string  `json:"key"`
	Compilation *bool    `json:"compilation"`
	Rating      *uint64  `json:"rating"`
	Stars       *uint64  `json:"stars"`
	Composer    *string  `json:"composer"`
	Grouping    *string  `json:"grouping"`
	Pictures    uint64   `json:"pictures"`
	Lyrics      bool     `json:"lyrics"`
	Fixed       []Fix    `json:"fixed"`
	Invalid     []Raw    `json:"invalid"`
}

// Fix is a clean field repaired from what the tag held, and how.
type Fix struct {
	Field string `json:"field"`
	Raw   string `json:"raw"`
	How   string `json:"how"`
}

// Raw is a clean field the tag held but that isn't usable: its raw text.
type Raw struct {
	Field string `json:"field"`
	Raw   string `json:"raw"`
}

// Frame is one frame of an ID3v2 tag, one field of an ID3v1 tag, or one
// comment or metadata block of a FLAC file. Which fields are set depends on
// Type.
type Frame struct {
	ID          string   `json:"id"`
	Size        int64    `json:"size"`
	Flags       []string `json:"flags"`
	Warnings    []string `json:"warnings"`
	Type        string   `json:"type"`
	Values      []string `json:"values"`
	Desc        *string  `json:"desc"`
	Lang        string   `json:"lang"`
	Text        string   `json:"text"`
	Mime        string   `json:"mime"`
	PictureType *uint64  `json:"picture_type"`
	PictureName string   `json:"picture_name"`
	DataSize    *uint64  `json:"data_size"`
	URL         string   `json:"url"`
	Email       string   `json:"email"`
	Rating      *uint64  `json:"rating"`
	Count       *uint64  `json:"count"`
	Owner       string   `json:"owner"`
	File        string   `json:"file"`
	Preview     string   `json:"preview"`
}

// decodeTag decodes the parser's JSON for one tag.
func decodeTag(offset int64, raw []byte) (Tag, error) {
	var t Tag
	if err := json.Unmarshal(raw, &t); err != nil {
		return t, fmt.Errorf("parser returned bad JSON at offset %d: %w", offset, err)
	}
	t.Offset = offset
	t.raw = raw
	return t, nil
}

// MarshalJSON writes the parser's own JSON with the offset put first.
func (t Tag) MarshalJSON() ([]byte, error) {
	if len(t.raw) < 2 || t.raw[0] != '{' {
		type plain Tag
		return json.Marshal(plain(t))
	}
	out := []byte(`{"offset":` + strconv.FormatInt(t.Offset, 10))
	if len(t.raw) > 2 {
		out = append(out, ',')
	}
	return append(out, t.raw[1:]...), nil
}
