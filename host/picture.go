package main

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"image"
	"image/png"
	"os"
	"strings"
	"syscall"
	"unsafe"

	// Cover art is JPEG or PNG; GIF turns up in old tags now and then.
	_ "image/gif"
	_ "image/jpeg"
)

// coverCols is the width a cover takes, left of the text. Its height in rows
// makes the box square on screen, from the terminal's cell shape.
const coverCols = 20

// coverBox is the cover's box: cells across and down, and its size in pixels.
type coverBox struct{ cols, rows, w, h int }

// newCoverBox sizes a square box coverCols wide on cells cellW by cellH pixels.
func newCoverBox(cellW, cellH int) coverBox {
	if cellW <= 0 || cellH <= 0 {
		cellW, cellH = 8, 16
	}
	rows := max(1, (coverCols*cellW+cellH/2)/cellH)
	return coverBox{coverCols, rows, coverCols * cellW, rows * cellH}
}

// winsize is the terminal's size in cells and in pixels; all zero when no
// terminal answers. It asks stdout, then stderr, then /dev/tty, since a
// process can have a terminal on its output without a controlling one.
// Pixels are zero when the terminal doesn't report them.
func winsize() (cols, rows, w, h int) {
	ask := func(fd uintptr) bool {
		var ws struct{ row, col, x, y uint16 }
		if _, _, e := syscall.Syscall(syscall.SYS_IOCTL, fd, uintptr(syscall.TIOCGWINSZ), uintptr(unsafe.Pointer(&ws))); e != 0 || ws.col == 0 {
			return false
		}
		cols, rows, w, h = int(ws.col), int(ws.row), int(ws.x), int(ws.y)
		return true
	}
	if ask(os.Stdout.Fd()) || ask(os.Stderr.Fd()) {
		return
	}
	if tty, err := os.Open("/dev/tty"); err == nil {
		defer tty.Close()
		ask(tty.Fd())
	}
	return
}

// cellSize is the terminal's cell size in pixels; zero when unknown.
func cellSize() (int, int) {
	cols, rows, w, h := winsize()
	if cols == 0 || rows == 0 {
		return 0, 0
	}
	return w / cols, h / rows
}

// fitted is img scaled to fit w by h pixels without changing its shape,
// centered on a transparent w by h canvas.
func fitted(img image.Image, w, h int) *image.NRGBA {
	r := img.Bounds()
	fw, fh := w, max(1, r.Dy()*w/max(1, r.Dx()))
	if fh > h {
		fw, fh = max(1, r.Dx()*h/max(1, r.Dy())), h
	}
	px := sample(img, fw, fh)
	out := image.NewNRGBA(image.Rect(0, 0, w, h))
	ox, oy := (w-fw)/2, (h-fh)/2
	for y := range fh {
		for x := range fw {
			p := px[y*fw+x]
			i := out.PixOffset(ox+x, oy+y)
			out.Pix[i], out.Pix[i+1], out.Pix[i+2], out.Pix[i+3] = p[0], p[1], p[2], 255
		}
	}
	return out
}

// coverMode is how a terminal shows pictures, if at all.
type coverMode int

const (
	coverNone   coverMode = iota // nothing reliable: --cover is skipped
	coverBlocks                  // half blocks in 24-bit color
	coverKitty                   // kitty graphics
	coverITerm                   // iTerm's inline images
)

// coverModeFor is the picture support the terminal's environment vouches for.
// Apple's Terminal has neither image protocol nor 24-bit color. tmux and
// screen drop image escapes unless set up to pass them, so they get half
// blocks, and only when 24-bit color is declared. Rex panes are Ghostty,
// which draws kitty graphics.
func coverModeFor(env func(string) string) coverMode {
	truecolor := env("COLORTERM") == "truecolor" || env("COLORTERM") == "24bit"
	switch {
	case env("TERM_PROGRAM") == "Apple_Terminal":
		return coverNone
	case env("TMUX") != "" || env("STY") != "" || strings.HasPrefix(env("TERM"), "screen") || strings.HasPrefix(env("TERM"), "tmux"):
		if truecolor {
			return coverBlocks
		}
		return coverNone
	case env("TERM_PROGRAM") == "iTerm.app" || env("LC_TERMINAL") == "iTerm2":
		return coverITerm
	case env("KITTY_WINDOW_ID") != "" || env("TERM") == "xterm-kitty" || env("TERM") == "xterm-ghostty":
		return coverKitty
	}
	switch env("TERM_PROGRAM") {
	case "rex", "ghostty", "WezTerm":
		return coverKitty
	}
	if truecolor {
		return coverBlocks
	}
	return coverNone
}

// kittyCover draws a cover filling box from the cursor, which stays where it
// is. The picture is fitted and padded to the box's exact pixels, so the
// terminal never stretches it. Image data goes in chunks of at most 4096
// base64 bytes, the most one escape may carry; the terminal sends no replies.
func kittyCover(img image.Image, box coverBox) (string, error) {
	var buf bytes.Buffer
	if err := png.Encode(&buf, fitted(img, box.w, box.h)); err != nil {
		return "", fmt.Errorf("encoding cover as PNG: %w", err)
	}
	enc := base64.StdEncoding.EncodeToString(buf.Bytes())
	var b strings.Builder
	for first := true; first || enc != ""; first = false {
		chunk := enc[:min(4096, len(enc))]
		enc = enc[len(chunk):]
		more := 0
		if enc != "" {
			more = 1
		}
		if first {
			fmt.Fprintf(&b, "\x1b_Ga=T,f=100,c=%d,r=%d,C=1,q=2,m=%d;%s\x1b\\", box.cols, box.rows, more, chunk)
		} else {
			fmt.Fprintf(&b, "\x1b_Gm=%d;%s\x1b\\", more, chunk)
		}
	}
	return b.String(), nil
}

// itermCover draws a cover filling box from the cursor with iTerm's inline
// image protocol, leaving the cursor where it was.
func itermCover(img image.Image, box coverBox) (string, error) {
	var buf bytes.Buffer
	if err := png.Encode(&buf, fitted(img, box.w, box.h)); err != nil {
		return "", fmt.Errorf("encoding cover as PNG: %w", err)
	}
	return fmt.Sprintf("\x1b]1337;File=inline=1;size=%d;width=%d;height=%d;preserveAspectRatio=1;doNotMoveCursor=1:%s\a",
		buf.Len(), box.cols, box.rows, base64.StdEncoding.EncodeToString(buf.Bytes())), nil
}

// blockCover is img as box.rows lines of box.cols half blocks: each cell
// shows two pixels, the top one in the foreground of ▀ and the bottom one in
// its background. The picture keeps its shape; the padding stays blank.
func blockCover(img image.Image, box coverBox) []string {
	pix := halfPixels(fitted(img, box.w, box.h), box)
	lines := make([]string, box.rows)
	for y := range box.rows {
		var b strings.Builder
		for x := range box.cols {
			t, u := pix.NRGBAAt(x, 2*y), pix.NRGBAAt(x, 2*y+1)
			switch {
			case t.A == 0 && u.A == 0:
				b.WriteString("\x1b[0m ")
			case u.A == 0:
				fmt.Fprintf(&b, "\x1b[0m\x1b[38;2;%d;%d;%dm▀", t.R, t.G, t.B)
			case t.A == 0:
				fmt.Fprintf(&b, "\x1b[0m\x1b[38;2;%d;%d;%dm▄", u.R, u.G, u.B)
			default:
				fmt.Fprintf(&b, "\x1b[38;2;%d;%d;%dm\x1b[48;2;%d;%d;%dm▀", t.R, t.G, t.B, u.R, u.G, u.B)
			}
		}
		b.WriteString("\x1b[0m")
		lines[y] = b.String()
	}
	return lines
}

// halfPixels averages a box.w by box.h picture into box.cols by box.rows*2
// half-block pixels, each a cell wide and half a cell tall. A pixel mostly
// over padding is transparent.
func halfPixels(src *image.NRGBA, box coverBox) *image.NRGBA {
	w, h := box.cols, box.rows*2
	out := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := range h {
		y0, y1 := y*box.h/h, max(y*box.h/h+1, (y+1)*box.h/h)
		for x := range w {
			x0, x1 := x*box.w/w, max(x*box.w/w+1, (x+1)*box.w/w)
			var r, g, b, a, n, lit uint64
			for sy := y0; sy < y1; sy++ {
				for sx := x0; sx < x1; sx++ {
					c := src.NRGBAAt(sx, sy)
					n++
					if c.A > 0 {
						r, g, b, lit = r+uint64(c.R), g+uint64(c.G), b+uint64(c.B), lit+1
					}
				}
			}
			if lit*2 >= n && lit > 0 {
				a = 255
				i := out.PixOffset(x, y)
				out.Pix[i], out.Pix[i+1], out.Pix[i+2], out.Pix[i+3] = uint8(r/lit), uint8(g/lit), uint8(b/lit), uint8(a)
			}
		}
	}
	return out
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

// maxCoverPixels bounds the cover decoded for display; a larger one is left
// out rather than decoded into gigabytes.
const maxCoverPixels = 25_000_000

// decodeCover decodes a cover image after checking its dimensions.
func decodeCover(data []byte) (image.Image, error) {
	cfg, _, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	if cfg.Width*cfg.Height > maxCoverPixels {
		return nil, fmt.Errorf("cover is %dx%d, too large to show", cfg.Width, cfg.Height)
	}
	img, _, err := image.Decode(bytes.NewReader(data))
	return img, err
}
