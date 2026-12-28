// Command tags prints every tag in audio files (ID3, APE, Lyrics3, FLAC
// metadata and MP4): colored text on a
// terminal, JSON lines otherwise. It never writes to the files it reads.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"iter"
	"os"
	"regexp"
	"strconv"
	"strings"
)

const usage = `usage: tags [--json | --text | --color | --check [--notes]] [--brief [--cover]] [--deep] [-j N] [FILE...]

Shows the tags in music files: title, artist, album, track, genre, cover
and the rest, as you'd see them in iTunes, plus everything else the file
holds, and what its audio is: format, bit rate, sample rate, length. It
only reads the files, never changes them.

On a terminal it prints colored text; piped, it prints JSON, one line per
file. NO_COLOR set to anything turns the color off.

  --brief   just the main fields, the way iTunes shows them
  --cover   with --brief, the cover art beside the fields
  --json    JSON even on a terminal
  --text    plain text, no color, even when piped
  --color   colored text even when piped or with NO_COLOR
  -j N      read N files at once (default 8)
  --deep    also read the whole file for tags in the middle (joined files)
  --check   print nothing for good files, "FILE: problems" for the rest
  --notes   with --check, also list notes that aren't problems: tags in odd
            places, frames stored compressed or encrypted, audio running past
            or short of what its info frame counts (exit status unchanged)
  -0        file list on stdin is NUL-separated (found by itself too)
  -h        this help

Exit status: 0 when every file was read (with or without tags), 65 when
--check found problems, 66 when a file can't be opened, 74 when reading
one fails, 70 on an internal error, 64 for bad usage.

With no FILE, it reads the list of files from stdin, one per line or
NUL-separated: fd -e mp3 | tags, or fd -0 -e mp3 | tags.

Formats read: ID3v1 and v1.1, Enhanced TAG, ID3v2.2, 2.3 and 2.4 (stacked at
the start, or appended at the end), APEv1 and v2, Lyrics3 v1 and v2, FLAC
metadata, and MP4 tags (m4a, mp4, m4b, m4p).
`

func main() {
	in := io.Reader(nil)
	if !isTerminal(os.Stdin) {
		in = os.Stdin
	}
	os.Exit(runWith(os.Args[1:], in, os.Stdout, os.Stderr, isTerminal(os.Stdout)))
}

// run is the command with no file list on stdin.
func run(args []string, stdout, stderr io.Writer, terminal bool) int {
	return runWith(args, nil, stdout, stderr, terminal)
}

// runWith is the whole command; it returns a BSD exit status: 0 when every
// file was read, 66 when one couldn't be opened, 74 when reading one failed,
// 70 when the parser misbehaved, 64 for bad usage; the most serious wins. With no FILE
// arguments it reads paths from stdin, when stdin is given.
func runWith(args []string, stdin io.Reader, stdout, stderr io.Writer, terminal bool) int {
	// NO_COLOR (no-color.org) turns color off when set to anything; --color
	// turns it back on.
	color := os.Getenv("NO_COLOR") == ""
	text := terminal
	brief, cover, nul, deep, check, notes := false, false, false, false, false, false
	jobs := 8
	var files []string
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "-h", "--help":
			fmt.Fprint(stdout, help(usage, terminal && color))
			return 0
		case "--json":
			text = false
		case "--color":
			text, color = true, true
		case "--text":
			text, color = true, false
		case "--brief":
			brief = true
		case "--cover":
			cover = true
		case "-0":
			nul = true
		case "--deep":
			deep = true
		case "--check":
			check = true
		case "--notes":
			notes = true
		case "-j", "--jobs":
			if i+1 >= len(args) {
				fmt.Fprintf(stderr, "tags: %s needs a number\n\n%s", a, usage)
				return exitUsage
			}
			n, err := strconv.Atoi(args[i+1])
			if err != nil || n < 1 {
				fmt.Fprintf(stderr, "tags: %s needs a number of 1 or more\n\n%s", a, usage)
				return exitUsage
			}
			jobs, i = n, i+1
		case "--":
			files = append(files, args[i+1:]...)
			i = len(args)
		default:
			if len(a) > 1 && a[0] == '-' {
				fmt.Fprintf(stderr, "tags: unknown option %s\n\n%s", a, usage)
				return exitUsage
			}
			files = append(files, a)
		}
	}
	if len(files) == 0 && stdin == nil {
		fmt.Fprint(stderr, usage)
		return exitUsage
	}
	// An empty list on stdin, as from a search that found nothing, is no
	// files to read, not a usage error.
	if len(files) == 0 {
		listed, err := io.ReadAll(stdin)
		if err != nil {
			fmt.Fprintf(stderr, "tags: reading the file list: %v\n", err)
			return exitIOErr
		}
		files = pathList(listed, nul)
	}
	status := 0
	enc := json.NewEncoder(stdout)
	enc.SetEscapeHTML(false)
	mode := coverNone
	if cover && brief && text && terminal {
		// Half blocks draw the picture in colored text, which no color rules out;
		// kitty and iTerm pictures are images, not colored text.
		switch mode = coverModeFor(os.Getenv); {
		case mode == coverNone:
			fmt.Fprintln(stderr, "tags: this terminal can't show pictures; --cover ignored")
		case mode == coverBlocks && !color:
			mode = coverNone
			fmt.Fprintln(stderr, "tags: this terminal shows pictures only in color; --cover ignored")
		}
	}
	withCover := mode != coverNone
	if check {
		for _, r := range readAll(files, jobs, false, deep) {
			status = worse(status, r.exit)
			lines := r.problems()
			if len(lines) > 0 {
				status = worse(status, exitDataErr)
			}
			if notes {
				for _, n := range r.notes() {
					lines = append(lines, "note: "+n)
				}
			}
			if len(lines) > 0 {
				fmt.Fprintf(stdout, "%s: %s\n", r.Path, strings.Join(lines, "; "))
			}
		}
		return status
	}
	for i, r := range readAll(files, jobs, withCover, deep) {
		status = worse(status, r.exit)
		if text {
			if i > 0 {
				fmt.Fprintln(stdout)
			}
			if brief {
				renderBrief(stdout, r, color, mode, terminal)
			} else {
				render(stdout, r, color)
			}
		} else if err := enc.Encode(r); err != nil {
			fmt.Fprintf(stderr, "tags: %v\n", err)
			return exitIOErr
		}
	}
	return status
}

// pathList splits a file list: on NUL bytes when it holds any (a path can't
// contain one) or when nul is set, else on newlines. Empty entries are
// dropped.
func pathList(b []byte, nul bool) []string {
	sep := "\n"
	if nul || bytes.IndexByte(b, 0) >= 0 {
		sep = "\x00"
	}
	var out []string
	for _, p := range strings.Split(string(b), sep) {
		if p = strings.TrimSuffix(p, "\r"); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// readAll reads files with up to jobs at once, so waits on the disk overlap,
// and yields the results in the order given, each as soon as it and all
// before it are done.
func readAll(files []string, jobs int, cover, deep bool) iter.Seq2[int, FileResult] {
	return func(yield func(int, FileResult) bool) {
		done := make([]chan FileResult, len(files))
		for i := range done {
			done[i] = make(chan FileResult, 1)
		}
		next := make(chan int)
		stop := make(chan struct{})
		defer close(stop)
		for range min(jobs, len(files)) {
			go func() {
				for i := range next {
					done[i] <- readFileWith(files[i], cover, deep)
				}
			}()
		}
		go func() {
			defer close(next)
			for i := range files {
				select {
				case next <- i:
				case <-stop:
					return
				}
			}
		}()
		for i := range files {
			if !yield(i, <-done[i]) {
				return
			}
		}
	}
}

// help is the usage text, colored for a terminal: the usage line's command
// bold, flags cyan, their placeholders dim.
func help(text string, color bool) string {
	if !color {
		return text
	}
	p := newPalette(true)
	lines := strings.Split(text, "\n")
	for i, l := range lines {
		switch {
		case strings.HasPrefix(l, "usage: "):
			rest := strings.TrimPrefix(l, "usage: tags")
			lines[i] = p.dim + "usage: " + p.reset + p.bold + "tags" + p.reset + flagSpans.ReplaceAllString(rest, p.cyan+"$0"+p.reset)
		case strings.HasPrefix(l, "  -"):
			flag, desc, _ := strings.Cut(strings.TrimPrefix(l, "  "), " ")
			lines[i] = "  " + p.cyan + flag + p.reset + " " + desc
		}
	}
	return strings.Join(lines, "\n")
}

// flagSpans matches the flags in the usage line.
var flagSpans = regexp.MustCompile(`--?[a-z]+`)

func isTerminal(f *os.File) bool {
	st, err := f.Stat()
	return err == nil && st.Mode()&os.ModeCharDevice != 0
}
