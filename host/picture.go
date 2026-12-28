package main

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	"image/png"
	"strings"

	// Cover art is JPEG or PNG; GIF turns up in old tags now and then.
	_ "image/gif"
	_ "image/jpeg"
)

// coverCols and coverRows are the fixed cells a cover takes, left of the text.
const coverCols, coverRows = 20, 10

// kittyTerminal tells whether the terminal's environment vouches for kitty
// graphics. Rex panes are Ghostty, which draws them. tmux and screen drop the
// protocol unless set up to pass it through, so they get half blocks.
func kittyTerminal(env func(string) string) bool {
	switch {
	case env("TMUX") != "" || env("STY") != "" || strings.HasPrefix(env("TERM"), "screen") || strings.HasPrefix(env("TERM"), "tmux"):
		return false
	case env("KITTY_WINDOW_ID") != "" || env("TERM") == "xterm-kitty" || env("TERM") == "xterm-ghostty":
		return true
	}
	switch env("TERM_PROGRAM") {
	case "rex", "ghostty", "WezTerm":
		return true
	}
	return false
}

// kittyCover draws a cover over coverCols by coverRows cells from the cursor,
// which stays where it is. Image data goes in chunks of at most 4096 base64
// bytes, the most one escape may carry; the terminal sends no replies.
func kittyCover(data []byte, img image.Image) (string, error) {
	if !bytes.HasPrefix(data, []byte("\x89PNG\r\n\x1a\n")) {
		var b bytes.Buffer
		if err := png.Encode(&b, img); err != nil {
			return "", fmt.Errorf("encoding cover as PNG: %w", err)
		}
		data = b.Bytes()
	}
	enc := base64.StdEncoding.EncodeToString(data)
	var b strings.Builder
	for first := true; first || enc != ""; first = false {
		chunk := enc[:min(4096, len(enc))]
		enc = enc[len(chunk):]
		more := 0
		if enc != "" {
			more = 1
		}
		if first {
			fmt.Fprintf(&b, "\x1b_Ga=T,f=100,c=%d,r=%d,C=1,q=2,m=%d;%s\x1b\\", coverCols, coverRows, more, chunk)
		} else {
			fmt.Fprintf(&b, "\x1b_Gm=%d;%s\x1b\\", more, chunk)
		}
	}
	return b.String(), nil
}

// blockCover is img as coverRows lines of coverCols half blocks: each cell
// shows two pixels, the top one in the foreground of ▀ and the bottom one in
// its background. Each pixel averages the area it covers.
func blockCover(img image.Image) []string {
	px := sample(img, coverCols, coverRows*2)
	lines := make([]string, coverRows)
	for y := range coverRows {
		var b strings.Builder
		for x := range coverCols {
			t, u := px[2*y*coverCols+x], px[(2*y+1)*coverCols+x]
			fmt.Fprintf(&b, "\x1b[38;2;%d;%d;%dm\x1b[48;2;%d;%d;%dm▀", t[0], t[1], t[2], u[0], u[1], u[2])
		}
		b.WriteString("\x1b[0m")
		lines[y] = b.String()
	}
	return lines
}

// sample scales img to w by h, averaging the source pixels under each one.
func sample(img image.Image, w, h int) [][3]uint8 {
	r := img.Bounds()
	out := make([][3]uint8, w*h)
	for y := range h {
		y0 := r.Min.Y + y*r.Dy()/h
		y1 := max(y0+1, r.Min.Y+(y+1)*r.Dy()/h)
		for x := range w {
			x0 := r.Min.X + x*r.Dx()/w
			x1 := max(x0+1, r.Min.X+(x+1)*r.Dx()/w)
			var sr, sg, sb, n uint64
			for sy := y0; sy < y1; sy++ {
				for sx := x0; sx < x1; sx++ {
					cr, cg, cb, _ := img.At(sx, sy).RGBA()
					sr, sg, sb, n = sr+uint64(cr), sg+uint64(cg), sb+uint64(cb), n+1
				}
			}
			out[y*w+x] = [3]uint8{uint8(sr / n >> 8), uint8(sg / n >> 8), uint8(sb / n >> 8)}
		}
	}
	return out
}
