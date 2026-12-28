# tags

Shows what's tagged in your music files: title, artist, album, track, cover,
DJ data, and everything else hiding in there. It reads every tag a file
holds, fixes text that was saved in the wrong encoding, and tells you which
values it fixed or couldn't make sense of.

It only ever reads. Your files are never changed.

![tags --brief --cover on a track: the cover beside title, artist, album, composer, track and disc, BPM, key, Traktor data and rating](.github/brief-cover.png)

## Try it

    tags song.mp3                  # everything, in color
    tags --brief song.mp3          # the main fields, the way iTunes shows them
    tags --brief --cover song.mp3  # the same, with the cover art beside it
    tags --check ~/Music/**/*.mp3  # quiet unless something is wrong

Give it a whole library through a pipe:

    fd -e mp3 -e m4a -e flac . ~/Music | tags --check
    fd -0 -e mp3 . ~/Music | tags > library.jsonl

On a terminal it prints readable, colored text. Piped somewhere else, it
prints JSON, one line per file, ready for `jq` or a database import. For the
readable view without color, in a pipe or a file, use `--text`:

    tags --text --brief song.mp3 | less
    NO_COLOR=1 tags song.mp3       # the usual way to turn color off

## The views

**Full** (the default) shows a line for the audio and the clean fields
first, then every tag in the file with all of its frames, so you can see
what each tag says on its own.

**Brief** (`--brief`) shows what a music app would: title, artist, album,
album artist, track and disc, year, genre, composer, grouping, work and
movement, comment, rating, plus a DJ section with key (as "Am · 8A"), BPM,
energy and any DJ software data. Traktor's own analysis of an MP3 gets a
line of its own: its tempo, key, cue points and loops, and the day it was
analyzed. A line for the audio follows the fields, and the fields that were
repaired are listed at the bottom; values that couldn't be read are shown in
red.

**Cover** (`--cover`, with `--brief`) draws the front cover in a square box
to the left. It works in kitty, Ghostty, WezTerm, iTerm2, Rex and other
terminals with true color. Where pictures can't be shown it says so once
and prints the rest.

**Check** (`--check`) prints nothing for a good file and one line for a file
with problems, each problem naming the tag it was found in:

    Anneessens.mp3: ID3v2.4.0: grouping repaired (double-encoded-utf8)

With `--notes` it also lists things that aren't wrong, such as a frame stored
compressed, which `tags` keeps as is (the JSON carries the zlib data for
anyone who wants to inflate it). Notes never change the exit status.

## Audio

Beside the tags, `tags` says what the audio is: its format, bit rate,
sample rate, channels and length, and the encoder when the file names one.
The brief view gives it one line:

    Audio         MP3 256 kbps VBR · 44.1 kHz stereo · 7:20.7

In the JSON it is the `audio` object, after `path` and `size`:

    "audio": {"format": "mp3", "version": "MPEG-1 Layer III",
      "sample_rate": 44100, "channels": 2, "mode": "joint stereo",
      "bitrate": 256, "vbr": true, "frames": 16872, "duration_ms": 440738,
      "encoder": "LAME3.100", "how": "xing"}

`bitrate` is in kbps, the average when `vbr` is true. `how` says where the
numbers come from:

- `xing`: an MP3's info frame (Xing, Info or VBRI), which counts its frames
- `estimate`: an MP3 without one, from the audio's size and the first
  frame's bit rate; exact for a constant bit rate
- `counted`: an MP3 without one, or whose audio runs past it or ends
  short of it, with `--deep`: every frame header read, so `frames` and
  the length are exact and `bitrate` is the true average; `skipped` gives
  the bytes skipped over between broken frames, and `trailing` or
  `truncated` those after the last whole frame, as junk or as a frame cut
  short
- `moov`: an MP4 file's sound track, with `bits` for ALAC
- `streaminfo`: a FLAC file's STREAMINFO, which also gives `bits` and
  `samples`

What a file doesn't say is left out. When an MP3's audio runs well past what
its info frame counts, as when two files were joined, or ends well short
of it, as when a download was cut, the length is estimated from the size
at the info frame's average bit rate, or with `--deep` counted frame by
frame. `info_frame` holds what the frame counts (`frames`, `bytes`, and
`duration_ms`, the length they make) and `bytes_past` or `bytes_short`,
how far the audio runs past them or ends short of them; the full view
gives that length too, and `--check --notes` says how far past or short
of it the audio is. With `--deep`, tags in the middle split the audio:
`streams` lists each part, and the length is their sum.

A WAV file of PCM sound and an AIFF file have no `audio` object: their
properties are not read. A WAV file holding MPEG audio is read as MPEG.

## What it reads

- ID3v1, ID3v1.1 and Enhanced TAG
- ID3v2.2, 2.3 and 2.4, including several stacked tags, tags appended at the
  end, and tags in the middle of joined files (with `--deep`)
- APEv1 and APEv2
- Lyrics3 v1 and v2
- FLAC metadata (Vorbis comments and pictures)
- MP4 tags: m4a, mp4, m4b, m4p

## What it fixes

Old taggers wrote text in all sorts of wrong ways. `tags` recognizes the
common ones, shows the corrected text, and keeps the original next to it:

- Windows-1252 text in a tag that says Latin-1 (curly quotes, "…")
- UTF-8 text in a tag that says Latin-1 ("ParaÃ­so" becomes "Paraíso")
- UTF-8 encoded twice
- UTF-16 with no byte-order mark
- UTF-8 in an ID3v2.3 tag, which doesn't allow it
- stray NUL bytes, and units written into numbers ("128 BPM")

Values that are present but make no sense (a date of "20O4", track "x/12",
a key of "Q") are kept as they were and marked invalid, not guessed at.

A text value over 1 MB is not read at all: `tags` says the field is too big,
with its size, and `--check` counts it as a problem. In the JSON every frame
has its offset in the tag, so a program that wants the value can read it
from the file.

## Exit status

Follows the BSD `sysexits` codes:

- 0: every file was read, whether or not it had tags
- 65: `--check` found problems
- 66: a file couldn't be opened
- 74: reading a file failed partway
- 70: something went wrong inside `tags`
- 64: bad usage

When several things go wrong, the most serious one wins.

## Options

    --brief     just the main fields
    --cover     with --brief, the cover beside them
    --check     quiet for good files, one line for the rest
    --notes     with --check, also list what isn't wrong but worth knowing:
                tags in odd places, frames stored compressed or encrypted,
                cover pictures holding an older tag's leftovers, audio
                running past or short of what its info frame counts
    --json      JSON even on a terminal
    --text      readable text with no color, even when piped
    --color     colored text even when piped or with NO_COLOR set
    --deep      also search the whole file for tags in the middle, and
                count the frames of an MP3 that has no info frame or
                one that miscounts the audio
    -j N        read N files at once (default 8)
    -0          the file list on stdin is NUL-separated (also detected)

## Speed

It reads the tags and, right after them, the first 4 KB of audio, and skips
picture data unless you ask for the cover. A library of about 40,000 MP3s takes well under a minute
from a spinning disk.

## Building

Needs Roc 0.1.0 (setup in `AGENTS.md`) and Go. From this folder:

    ./build.sh

That checks and tests the Roc code, builds the library and `./tags`, and
runs the Go tests. `./build.sh release` builds it optimized, for installing. How it's put together is in `AGENTS.md`.

## License

MIT, see `LICENSE`. By Caio Chassot.
