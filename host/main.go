// Command id3 prints every tag in audio files (ID3, APE, Lyrics3, FLAC
// metadata and MP4): colored text on a
// terminal, JSON lines otherwise. It never writes to the files it reads.
package main

import (
	"encoding/json"
	"fmt"
	"io"
	"os"
	"regexp"
	"strings"
)

const usage = `usage: id3 [--json | --color] [--brief [--cover]] FILE...

Prints every tag in each FILE: stacked ID3v2 tags at the start, an APE
tag, FLAC metadata or an MP4 file's tags after them, then ID3v1, Enhanced
TAG, appended ID3v2.4, APE and Lyrics3 tags at the end. For each it shows a
clean summary (title, artist, track, date, genre...) and the raw frames.
Files are only read.

Output is colored text when stdout is a terminal, and JSON otherwise:
one object per file, one per line.

  --json    JSON even on a terminal
  --color   colored text even when piped
  --brief   only what iTunes shows, from the main tag, all decoded
  --cover   with --brief, the cover art at a fixed size left of the text
  -h        this help
`

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr, isTerminal(os.Stdout)))
}

// run is the whole command; it returns the exit status: 0 when every file
// was read, 1 when any could not be, 2 for bad usage.
func run(args []string, stdout, stderr io.Writer, terminal bool) int {
	text := terminal
	brief, cover := false, false
	var files []string
	for i, a := range args {
		switch a {
		case "-h", "--help":
			fmt.Fprint(stdout, help(usage, terminal))
			return 0
		case "--json":
			text = false
		case "--color":
			text = true
		case "--brief":
			brief = true
		case "--cover":
			cover = true
		case "--":
			files = append(files, args[i+1:]...)
		default:
			if len(a) > 1 && a[0] == '-' {
				fmt.Fprintf(stderr, "id3: unknown option %s\n\n%s", a, usage)
				return 2
			}
			files = append(files, a)
			continue
		}
		if a == "--" {
			break
		}
	}
	if len(files) == 0 {
		fmt.Fprint(stderr, usage)
		return 2
	}
	status := 0
	enc := json.NewEncoder(stdout)
	enc.SetEscapeHTML(false)
	for i, path := range files {
		r := readFileWith(path, terminal && text && brief && cover)
		if r.Error != "" {
			status = 1
		}
		if text {
			if i > 0 {
				fmt.Fprintln(stdout)
			}
			if brief {
				renderBrief(stdout, r, true, cover, kittyTerminal(os.Getenv), terminal)
			} else {
				render(stdout, r, true)
			}
		} else if err := enc.Encode(r); err != nil {
			fmt.Fprintf(stderr, "id3: %v\n", err)
			return 1
		}
	}
	return status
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
			rest := strings.TrimPrefix(l, "usage: id3")
			lines[i] = p.dim + "usage: " + p.reset + p.bold + "id3" + p.reset + flagSpans.ReplaceAllString(rest, p.cyan+"$0"+p.reset)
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
