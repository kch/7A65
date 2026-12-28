package main

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"
)

// FileResult is everything read from one file. Each tag keeps the JSON the
// Roc parser produced, with the tag's offset in the file added, so the JSON
// output loses nothing the parser reported.
type FileResult struct {
	Path  string   `json:"path"`
	Size  int64    `json:"size"`
	Audio *Audio   `json:"audio,omitempty"`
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
	exitDataErr  = 65 // --check found problems in a file
	exitNoInput  = 66 // a file can't be opened: missing, no permission, not a regular file
	exitSoftware = 70 // the parser misbehaved; a Roc crash also exits 70
	exitIOErr    = 74 // reading a file failed partway
)

// worse is the more serious of two exit statuses: a parser fault over a
// read error over a file that couldn't be opened over problems found.
func worse(a, b int) int {
	rank := map[int]int{exitOK: 0, exitDataErr: 1, exitNoInput: 2, exitIOErr: 3, exitSoftware: 4}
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
	Title         *string  `json:"title"`
	Artist        *string  `json:"artist"`
	Album         *string  `json:"album"`
	AlbumArtist   *string  `json:"album_artist"`
	Track         *uint64  `json:"track"`
	TrackTotal    *uint64  `json:"track_total"`
	Disc          *uint64  `json:"disc"`
	DiscTotal     *uint64  `json:"disc_total"`
	Date          *string  `json:"date"`
	Year          *uint64  `json:"year"`
	Genres        []string `json:"genres"`
	Comment       *string  `json:"comment"`
	BPM           *string  `json:"bpm"`
	Key           *string  `json:"key"`
	Camelot       *string  `json:"camelot"`
	Energy        *uint64  `json:"energy"`
	DJData        []string `json:"dj_data"`
	Traktor       *Traktor `json:"traktor"`
	Compilation   *bool    `json:"compilation"`
	Rating        *uint64  `json:"rating"`
	Stars         *uint64  `json:"stars"`
	Composer      *string  `json:"composer"`
	Work          *string  `json:"work"`
	MovementName  *string  `json:"movement_name"`
	Movement      *uint64  `json:"movement"`
	MovementTotal *uint64  `json:"movement_total"`
	Grouping      *string  `json:"grouping"`
	Pictures      uint64   `json:"pictures"`
	Lyrics        bool     `json:"lyrics"`
	Fixed         []Fix    `json:"fixed"`
	Invalid       []Raw    `json:"invalid"`
	TooBig        []Big    `json:"too_big"`
}

// Big is a clean field in a frame too big to read, and the size of the
// frame's text. The frame says where its bytes are in the file.
type Big struct {
	Field string `json:"field"`
	Size  uint64 `json:"size"`
}

// Traktor is the analysis Traktor keeps in a TRAKTOR4 PRIV frame. Times are
// in milliseconds and hot cue slots count from 0, as stored.
type Traktor struct {
	Version    *int64       `json:"version"`
	Analyzed   *string      `json:"analyzed"`
	BPM        *float64     `json:"bpm"`
	BPMQuality *uint64      `json:"bpm_quality"`
	Key        *string      `json:"key"`
	Camelot    *string      `json:"camelot"`
	Cues       []TraktorCue `json:"cues"`
	Loops      []TraktorCue `json:"loops"`
	Grid       []TraktorCue `json:"grid"`
}

// TraktorCue is a cue point, a loop or a grid marker. Only a cue point has
// a kind, and only a loop a length.
type TraktorCue struct {
	Name     string  `json:"name"`
	Kind     string  `json:"kind"`
	StartMS  float64 `json:"start_ms"`
	LengthMS float64 `json:"length_ms"`
	HotCue   *uint64 `json:"hotcue"`
}

// Fix is a clean field repaired from what the tag held, and how.
type Fix struct {
	Field string `json:"field"`
	Raw   string `json:"raw"`
	How   string `json:"how"`
}

// TextValue is one value of a text frame. A repaired value also carries
// the text as the tag's declared encoding reads it, the stored bytes in hex,
// and the fix.
type TextValue struct {
	Text   string `json:"text"`
	Stored string `json:"stored"`
	Bytes  string `json:"bytes"`
	Fix    string `json:"fix"`
}

// texts is the text of each value.
func texts(values []TextValue) []string {
	out := make([]string, len(values))
	for i, v := range values {
		out[i] = v.Text
	}
	return out
}

// Raw is a clean field the tag held but that isn't usable: its raw text.
type Raw struct {
	Field string `json:"field"`
	Raw   string `json:"raw"`
}

// Frame is one frame of an ID3v2 tag, one field of an ID3v1 tag, or one
// comment or metadata block of a FLAC file. Which fields are set depends on
// Type.
// AfterImage is what a picture frame holds past its image's end: the byte
// count and the frames found there, left by an earlier tag.
type AfterImage struct {
	Size   uint64   `json:"size"`
	Frames []string `json:"frames"`
}

type Frame struct {
	ID string `json:"id"`
	// Where the bytes Size counts start, from the start of the tag.
	Offset      int64       `json:"offset"`
	Size        int64       `json:"size"`
	Flags       []string    `json:"flags"`
	Warnings    []string    `json:"warnings"`
	Type        string      `json:"type"`
	Encoding    string      `json:"encoding"`
	Values      []TextValue `json:"values"`
	Desc        *string     `json:"desc"`
	Lang        string      `json:"lang"`
	Mime        string      `json:"mime"`
	PictureType *uint64     `json:"picture_type"`
	PictureName string      `json:"picture_name"`
	DataSize    *uint64     `json:"data_size"`
	URL         string      `json:"url"`
	Email       string      `json:"email"`
	Rating      *uint64     `json:"rating"`
	Count       *uint64     `json:"count"`
	Owner       string      `json:"owner"`
	File        string      `json:"file"`
	Preview     string      `json:"preview"`
	// A compressed frame's zlib stream, for whoever wants to inflate it.
	DataBase64       string  `json:"data_base64"`
	DecompressedSize *uint64 `json:"decompressed_size"`
	// A TRAKTOR4 PRIV frame's decoded analysis.
	Traktor *Traktor `json:"traktor"`
	// How a frame too big to read is stored unsynchronized: "no", or by the
	// whole "tag" or the "frame" itself.
	Unsynchronized string `json:"unsynchronized"`
	// What a picture frame holds past its image's own end.
	AfterImage *AfterImage `json:"after_image"`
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

// problems lists what is wrong with a file, for --check: a read error, notes
// about tags that run past their space, tag and frame warnings, and clean
// fields that held unusable values. Notes that only say where a tag was found
// are not problems.
// placeNote reports whether a file note only says where a tag sits, which
// is unusual but not wrong.
func placeNote(n string) bool {
	return strings.Contains(n, " follows ") || strings.Contains(n, "in the middle of the file")
}

// afterImageText describes what a picture frame holds past its image.
func afterImageText(a *AfterImage) string {
	s := "picture frame runs " + bytesText(a.Size) + " past its image"
	if len(a.Frames) > 0 {
		s += ", holding frames " + strings.Join(a.Frames, " ")
	}
	return s
}

// notes lists what --check --notes adds: things worth knowing that are not
// problems, so they never change the exit status. Tags in unusual places,
// audio running past what its info frame counts, and frames stored
// compressed or encrypted, which are kept but not decoded.
func (r FileResult) notes() []string {
	var out []string
	for _, n := range r.Notes {
		if placeNote(n) {
			out = append(out, n)
		}
	}
	out = append(out, audioNotes(r.Audio)...)
	for _, t := range r.Tags {
		for _, f := range t.Frames {
			if f.Type == "compressed" || f.Type == "encrypted" {
				out = append(out, tagName(t)+" "+f.ID+": "+f.Type+", not decoded")
			}
			if a := f.AfterImage; a != nil {
				out = append(out, tagName(t)+" "+f.ID+": "+afterImageText(a))
			}
		}
	}
	return out
}

func (r FileResult) problems() []string {
	if r.Error != "" {
		return []string{r.Error}
	}
	var out []string
	for _, n := range r.Notes {
		if !placeNote(n) {
			out = append(out, n)
		}
	}
	for _, t := range r.Tags {
		name := tagName(t)
		for _, w := range t.Warnings {
			out = append(out, name+": "+w)
		}
		for _, f := range t.Frames {
			for _, w := range f.Warnings {
				out = append(out, name+" "+f.ID+": "+w)
			}
		}
		for _, fix := range t.Clean.Fixed {
			out = append(out, fmt.Sprintf("%s: %s repaired (%s)", name, fix.Field, fix.How))
		}
		for _, bad := range t.Clean.Invalid {
			out = append(out, fmt.Sprintf("%s: %s %q is %s", name, bad.Field, bad.Raw, invalidNote(bad.Field)))
		}
		for _, big := range t.Clean.TooBig {
			out = append(out, fmt.Sprintf("%s: %s is %s, too big to read", name, big.Field, bytesText(big.Size)))
		}
	}
	return out
}
