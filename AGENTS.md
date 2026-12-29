# Working on tags

`tags` reads the metadata in music files and prints it as text or JSON. The
README says what it does for people; this file says how it's built and the
rules for changing it.

## Hard rules

- Read only. The tool never writes to a file it reads, and nothing you run
  while working on it may write to, move or delete anything in a music
  library. Test on copies or on the synthetic fixtures.
- Report, don't guess. A value that can be repaired by a known rule is
  `Fixed` with the raw text kept; a value that can't be read is `Invalid`
  with the raw text kept. Nothing is silently dropped or invented.
- One file, one reading. Combining several tags, or tags with a library's
  records, is a separate, later tool's job.
  `tags` gives each tag's own clean record.
- Output must not change by accident. Before and after any refactor, compare
  `--json` output over a set of real files (see Testing).

## Design

Two ideas shape the code, in Roc and in Go alike:

- **"Functional Core, Imperative Shell"** (Gary Bernhardt, Destroy All
  Software; also his talk "Boundaries"). The decisions live in pure
  functions that take data and return data; reading files, printing and
  other effects stay in a thin outer layer that calls them. Here the Roc
  parsers are the core and the Go host is the shell, and inside the host the
  same split holds: finding regions, picking a cover mode or listing
  problems are plain functions over values, kept apart from the code that
  opens files and writes to the terminal.
- **"Making Impossible States Impossible"** (Richard Feldman, elm-conf
  2016). Shape the types so a wrong value can't be built: a union instead of
  a string or a pair of flags, an opaque type with a checked constructor
  instead of a bare number (`Date`, `MusicalKey`, `StarCount`), `Field`
  instead of a value plus a separate "was it repaired" flag. Broken input
  still has to be represented, so it gets its own honest variant (`Invalid`,
  a warning on the frame) rather than a value that pretends to be valid.

## Shape

    file ──► Go host: find byte regions ──► Roc: parse each region ──► JSON ──► Go: print
            (reads only the audio's start)     (pure, bounds-checked)

- **Go host (`host/`)** opens the file, finds where each tag sits (with the
  `regions` package), reads only those bytes, and hands each region to
  Roc. For the audio it hands Roc the first bytes after the tags at the
  start (an MP3's first frames), a FLAC file's metadata or an MP4 file's
  moov box, with the size of the audio. It decodes the JSON into typed
  structs and prints the full, brief, check or JSON view, with the cover.
- **Roc** parses one region at a time and returns JSON. It never sees a path
  or does I/O. Three entry points cross into C: `roc_parse` (bytes in, JSON
  out), `roc_cover` (bytes in, picture bytes out) and `roc_audio` (audio
  parts in, the `audio` object's JSON out, empty when there is none).
- `host/roc_runtime.c` holds the Roc runtime symbols and the calls into Roc.
  `host/roc_archive.go` is generated: it holds the archive's hash so Go
  relinks when the Roc library changes.

## Roc modules

- `Model.roc`: every shared type (`Tag`, `Frame`, `Body`, `TextValue`,
  `TextEncoding`, `Clean`, `Field`, `Fix`, `Date`, `MusicalKey`, `Rating`,
  `Position`, and for the audio `Audio`, `MpegStream`, `Duration`) and the
  helpers that build clean values. Read this first.
- `Bytes.roc`: reading numbers and text out of bytes, encodings, and the
  encoding repairs shared by every format.
- `Tags.roc`: picks the parser by magic bytes, runs the UTF-8 repair pass for
  APE, FLAC and MP4, writes JSON, and extracts covers.
- `Id3.roc` (ID3v2, Enhanced TAG, ID3v1), `Ape.roc`, `Lyrics3.roc`,
  `Flac.roc`, `Mp4.roc`: one parser each, all producing the same `Tag`.
- `Traktor.roc`: the analysis Traktor keeps in a PRIV frame owned by
  TRAKTOR4, a tree of chunks, decoded into `Model.TraktorAnalysis`. `Id3`
  calls it; damage anywhere makes the whole reading an error, and the frame
  stays `Owned` with a warning.
- `Mpeg.roc`: MPEG audio frame headers, the info frame (Xing, Info or
  VBRI) in the first frame and the LAME tag after it, and the walk over
  every frame header of a stream without one. `Audio.roc` reads the
  parts the host sends for `roc_audio`, hands each to `Mpeg`, `Mp4.audio`
  or `Flac.audio` by its magic, and writes the `audio` JSON.
- `JsonOut.roc` escapes and assembles JSON; `Names.roc` holds the genre,
  picture type and ID3v2.2 frame ID tables.
- `Checks.roc`: invariants of the fixed tables and layouts (bit rates,
  flag bits, field offsets, name tables) as top-level constants. Roc
  evaluates those at compile time, and a `crash` in one is a compile
  error, so a table that breaks one doesn't build. Nothing imports it;
  `build.sh` checks it on its own. A new fixed table gets its checks here.
- `main.roc`: a package listing the parser modules, for apps in other
  directories, the fuzz targets in `fuzz/`. `app.roc` imports the modules
  directly. A new module goes in its list.

Every parser turns damage into a warning on the frame or tag and carries on.
A parser must never crash on any input: every read is bounds-checked, and
unsigned arithmetic uses `Bytes.sat_sub` where it could go below zero.

## Types worth knowing

- `Field(a)`: `Missing`, `Known(a)`, `Fixed({ value, raw, how })`,
  `Invalid(raw)` or `TooBig(size)`. Clean text, dates, positions, tempo, key
  and energy use it.
- `TooBig`: a frame of text over `Model.max_text` (1 MB) is not decoded or
  copied. Its body is `TooBig({ size, unsync })`, saying how its bytes are
  stored unsynchronized, the clean field it would give is `TooBig(size)`,
  listed in the JSON's `too_big`, and a consumer reads the frame from the
  file by its offset: its `data_size` is what it takes there as stored, so
  in a tag unsynchronized as a whole it includes the 0x00 bytes resync drops. Pictures are never copied into the JSON, so they have
  no limit.
- `TextValue`: one value of a text, user-text or ID3v1 field frame, with
  its own repair when reading it took one: the text the fix started from
  (`stored`), the stored bytes and the `Fix`. `Model.plain` builds a value
  that needed none. In the JSON a plain value is `{"text"}`, a repaired one
  `{"text", "stored", "bytes", "fix"}`, with the bytes in lowercase hex.
- `Frame`: one frame, field, item or comment. Its `offset`, from the start
  of the tag region, is where the bytes its `size` counts begin as stored:
  an ID3v2 frame's data after its header, an APE item's value, a FLAC
  block's or comment's data after its length, a whole MP4 item box. With
  the tag's own offset, a consumer can read any frame from the file. In an
  ID3v2.2 or 2.3 tag unsynchronized as a whole, the stored bytes still hold
  the 0x00 bytes resync drops.
- `TextEncoding`: the encoding a frame of text values declares (`latin-1`,
  `utf-16`, `utf-16be`, `utf-8` in the JSON's `encoding`). Frames that hold
  no stored text have none.
- `Fix` is a closed union of repair kinds. Adding one means adding its
  kebab-case name in `Model.fix_name` and, if it's user-facing, a line in
  the README.
- `Date`, `MusicalKey`, `StarCount` and `Percentage` are opaque with checked
  constructors: an out-of-range value can't be built. So are `Bpm` and
  `Millis`, Traktor's floats kept as stored, which take only finite values.
- Where the source has a limited set of variants (tag kinds, APE versions),
  use a union, not a number or a string.
- `Audio`: one MPEG stream, two or more joined (`Joined` holds a first, a
  second and the rest, so it can't hold fewer), an MP4 sound track or a
  FLAC stream. An MPEG stream's `MpegLength` says how its length is known:
  `Counted` by its info frame, `Sized` from its bytes with no info frame,
  `Walked` by reading every frame header when there is none and the host
  sent all of the audio (`Reach` `Whole`, with `--deep`), `Miscounted`
  when the audio runs clearly past what the info frame counts or ends
  clearly short of it, or `WalkedMiscounted`, such a stream walked from
  the frame after its info frame. Both keep the info frame's `InfoCount`
  apart from the audio's own length, so the JSON gives both; its `how`
  follows from the variant (`xing`, `estimate`, `counted`). `Duration` is
  opaque, a length in units of a scale that is never 0.

## Region finding (Go)

The package `regions` (`regions/regions.go`, import path
`github.com/kch/7A65/regions`), plain Go with no Roc in it, so other tools
can import it. It only reads; it never prints or exits. `Find` gives the
regions and notes, `MidTags` the tags in the middle. Each `Region` has its
offset, its bytes and its `Kind` (ID3v2, APE, FLAC metadata, MP4 moov...).
`Scan` also gives the span between the tags at the start and those at the
end (`Between`, the audio in an MP3 or FLAC file) and its first 4 KB
(`Head`), read right after the tags at the start, where `Find` reads
anyway; it can run past `Between`'s end. `Layout.MP4` says the file is
MP4, whose audio only its moov box tells. The host reads more of a
stretch only when its start shows no MPEG frame (64 KB, then 1 MB past
the zero bytes it starts with), and with `--deep` sends Roc all of a
stretch (up to 256 MB) when its stream's length would be estimated (no
info frame, or one that miscounts the audio), so Roc walks its frames.
A WAV file of PCM sound or an AIFF file has no audio object.

`Find` looks for, in order: stacked ID3v2 tags at the start (and one more
after a gap of up to 4 KB), an APE header or FLAC metadata or an MP4 `moov`
box, then the end tags (ID3v1, Enhanced TAG, APE, Lyrics3, appended
ID3v2.4, footerless appended ID3v2.3). `--deep` scans the whole file for
tags in the middle.

Limits that keep a damaged file from eating memory: 64 MB for APE and FLAC
metadata and for `moov`, 25 megapixels for a cover. Non-regular files are
refused before they're opened.

Unless `--cover` is given, ID3v2 picture frames are read sparsely: the first
kilobyte, with the rest left zero, so sizes and positions don't change.
Wherever that could misread the layout, `sparseID3` reads the whole tag.

## Setting up Roc

`tags` is pinned to Roc 0.1.0, the release, not a nightly: the next
version breaks this code (functions can't close over a `var`, `->` stops
being a pipe). Go is the usual toolchain; any recent Go works.

1. The compiler, from the 0.1.0 release. Pick the tarball for the machine:
   `macos_apple_silicon`, `macos_x86_64`, `linux_x86_64` or `linux_arm64`.

        v=0.1.0 p=macos_apple_silicon
        mkdir -p ~/.local/share/roc/$v && cd ~/.local/share/roc/$v
        gh release download $v -R roc-lang/roc -p "roc-$p-$v.tar.gz"
        tar xzf roc-$p-$v.tar.gz
        ln -sf "$PWD/roc-$p-$v/roc" ~/.local/bin/roc
        roc version          # Roc compiler version 0.1.0

   Downloaded with a browser instead, macOS quarantines the binary; clear it
   with `xattr -d com.apple.quarantine roc`.

2. Roc's source at the same tag. `build.sh` regenerates the C header with
   `roc glue`, and the glue spec, `src/glue/src/CGlue.roc`, isn't in the
   tarball.

        git clone --depth 1 --branch 0.1.0 https://github.com/roc-lang/roc ~/src/roc

   Elsewhere is fine: set `ROC_SRC` to the checkout.

3. Check: `./build.sh` runs to the Go tests without errors.

Mismatched versions show up as parse or type errors in code that builds
here, or as a glue header that differs from `glue/roc_platform_abi.h` in
git. `.agents/roc-notes.md` has the language notes for 0.1.0, and
`.agents/roc-go-interop.md` how the Go host and Roc fit together.

## Building

    ./build.sh           # fast, for working on it: Roc --opt=size, about 6 s
    ./build.sh release   # optimized for speed: Roc --opt=speed, about 20 s

Output is the same either way; the release binary uses about half the CPU
reading tags. Build release for anything installed or measured.

Runs `roc check`, `roc test` for each module, regenerates the C glue,
builds `lib/<target>/libapp.a`, writes `host/roc_archive.go`, builds
`./tags`, and runs `go test`. Look at the whole output: a `tail -1` can
hide a compile error above it. Warnings fail `roc check` (exit 2),
shadowing included, so a local can't reuse a name from an outer scope.

## Testing

- Roc: `expect` blocks at the bottom of each module, on byte-level
  fixtures. `roc test Module.roc`.
- Roc notes: `.agents/checks/check-notes.sh` checks the claims in
  `.agents/roc-notes.md` and `roc-style.md` that running code can, with
  expects in `NotesChecks.roc` and small snippets compiled on their own.
  A claim added to the notes gets its check there.
- Go: `host/main_test.go` builds synthetic files with every kind of tag and
  checks the whole command, including exit codes, the views, stdin lists,
  cover modes, and that every Roc allocation is released.
- Fuzzing: `./fuzz.sh` builds the targets in `fuzz/` on roc-star and runs
  each for a minute; `fuzz/README.md` says what they check. Not part of
  `build.sh`, as the fuzz build alone takes about 20 s.
- Real files: keep a list of files that cover the odd cases and compare
  `./tags --json` before and after a change with `jq -S -c` on each line.
  An unchanged output is the bar for any refactor.

For each bug fix, put the bug back by hand and check that the new test
fails, then restore the fix, before committing: a test that passes with
the bug in place guards nothing. Keep each new `expect` to one claim
where practical. A failing expect prints its expression and the values
of top-level constants it names, not what its calls returned, so when
`expect f(a) == x and g(b) == y` fails, nothing says which half broke.

All fixtures are synthetic. Never commit real music or real tags.

## Style

- Roc: `.agents/roc-style.md` (from Richard Feldman's own code) and
  `.agents/roc-notes.md` (what this project learned). In short: use the
  strictest form that fits. A `map` is only a map, a `fold` only a fold, a
  `match` only a choice; `match` over tuples instead of `else if` chains;
  `while` only for byte cursors whose next step depends on what was just
  read; guard clauses with `return`; never a flag carried through a fold.
- Go: `gofmt`, small functions, typed structs for the JSON.
- Comments say what the code does and why, never what it used to do.
- American spelling. No em dashes in comments, docs or commit messages.
- Commits: one change each; see Commits.

## Commits

Subject `area[, area]: summary`: lowercase, imperative, no period at the
end. The area is the changed package's path relative to the module
(`regions`, `host`), a top-level directory (`doc`), or `all`. The body is
wrapped at 72 columns and reads like a release note: what changes for
people using the tool or the package, and why, not how the code changed.
The last line is the `Co-Authored-By` trailer when an agent wrote the
change.

`.githooks/commit-msg` checks the subject and the line lengths. A fresh
clone turns it on once with:

    git config core.hooksPath .githooks

That turns off the hooks in `.git/hooks`. A checkout that keeps hooks of
its own there runs this one from `.git/hooks/commit-msg` instead:

    #!/bin/sh
    exec "$(git rev-parse --show-toplevel)/.githooks/commit-msg" "$@"

## Problems and notes

`--check` reports problems; `--check --notes` adds notes. Both come from
the JSON, in `host/tag.go`: `problems()` and `notes()`.

- A problem is something wrong with the tag: a warning on a tag or frame,
  a repaired (`Fixed`) or unusable (`Invalid`) clean field, a field too big
  to read. Any problem makes `--check` exit 65.
- A note is worth knowing but not wrong: a tag in an unusual place, a frame
  stored compressed or encrypted (kept, not decoded), a picture frame that
  runs past its image's end (an older tag's frames buried after it; the
  host reads a picture frame whole only when its last bytes aren't an image
  end marker), MP3 audio that runs past what its info frame counts or
  ends short of it (the `audio` object's `info_frame`, as in a joined file
  or a cut download). Notes never change the exit status.

A new check goes in one or the other by that test: would a careful tagger
have written this? If not, it's a problem.

## Exit codes

BSD `sysexits`, chosen in `host/tag.go`: 0 ok, 64 usage, 65 problems found
by `--check`, 66 can't open, 70 internal error, 74 I/O error. Across many
files the most serious wins (`worse()`).
