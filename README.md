# tags

Prints every ID3, APE, Lyrics3 and MP4 tag and FLAC metadata section in audio files. Never writes to the files it reads.

    id3 [--json | --color] FILE...

On a terminal it prints colored text: for each tag a clean summary (title,
artist, album, track, disc, date, genre, comment, BPM, key, compilation,
rating), then the raw frames. Piped, it prints JSON, one object per file per
line. `--json` and `--color` force either. Exit status is 1 when a file could
not be read, 2 for bad usage.

## What it reads

- ID3v2.2, 2.3 and 2.4 tags, stacked at the start of the file, and an ID3v2.4
  tag appended at the end (found by its "3DI" footer).
- ID3v1 and ID3v1.1, and Enhanced TAG ("TAG+").
- APEv1 and APEv2, with header, footer or both, at the end of the file (also
  after ID3v1) or, with a header, at the start.
- Lyrics3 v1 and v2, at the end of the file.
- FLAC metadata, including in files with an ID3v2 tag in front or an ID3v1
  tag at the end, which are read too.

FLAC details handled: STREAMINFO (sample rate, channels, bits per sample,
total samples per channel as `frames`), VORBIS_COMMENT (vendor and one frame
per comment, keys matched in any case), PICTURE (type, MIME, description,
size, and the image for `--cover`), and the type and size of PADDING,
APPLICATION, SEEKTABLE and CUESHEET blocks. In the summary, repeated text
keys such as ARTIST are joined with "; ", GENRE gives several genres, and
numbers, dates and COMMENT take the first value. Track and disc totals come
from TRACKTOTAL, TOTALTRACKS, DISCTOTAL, TOTALDISCS or "3/12". A RATING up to
5 counts as stars and up to 100 as a percentage. Repeated keys, comments
without "=", invalid UTF-8, a second VORBIS_COMMENT block, block type 127 and
lengths that run past the end are warnings. COVERART and
METADATA_BLOCK_PICTURE comments (base64 pictures) are reported by size, not
decoded. The text view cuts a comment value at 500 characters; JSON keeps it
whole.
- MP4 tags (m4a, mp4, m4b, m4p): the iTunes items in moov/udta/meta/ilst,
  with ID3 tags glued on the front or the end of the file read as above.

ID3v2 details handled: syncsafe sizes, whole-tag unsynchronization (2.2,
2.3), per-frame unsynchronization and data length indicators (2.4), the
extended header, frame flags, and 2.4 frame sizes that some writers stored as
plain integers. Text in all four encodings, 2.4 multiple values, TXXX,
COMM, USLT, APIC and PIC (type, MIME, description and size, not the image),
URL frames and WXXX, POPM, UFID, PRIV and GEOB. Anything else is shown with
its ID, size and a short preview. Compressed and encrypted frames are
reported as such, not decoded.

APE items are one frame each: text with its NUL-separated values (UTF-8,
or Latin-1 when not valid UTF-8), external locators as "url" frames flagged
"external", and binary items as "unknown" frames flagged "binary", with size
and a short hex preview. ReplayGain and MP3GAIN items stay frames only.
Lyrics3 v2 fields (IND, LYR, INF, AUT, EAL, EAR, ETT, IMG and any other) are
Latin-1 text frames; EAL, EAR and ETT fill the album, artist and title of the
clean summary.

MP4 details handled: a file is MP4 when an `ftyp` box starts it (after any
ID3v2 tags). The host walks the top-level boxes by their headers alone
(64-bit sizes, size 0 running to the end), so the audio in `mdat` is never
read and `moov` is found before or after it, and hands Roc only the `moov`
box. In it, meta in iTunes style (with version and flags) and in QuickTime
style (without), every item with its data boxes decoded by type code:
UTF-8, UTF-16, signed and unsigned integers, JPEG, PNG and BMP covers, and
implicit values (trkn and disk pairs, numbers such as tmpo, cpil, gnre and
rtng). Free-form `----` items show as their mean and name, such as
"com.apple.iTunes:iTunNORM". Each frame's flags name its data type. An item
with no data box, several data boxes in one item, text padded with NULs,
trkn or disk of odd length or stored as text, a box whose size breaks its
parent, and more than one udta or meta box each become a warning; reading
goes on. An ID3v1 look-alike at the end of the file that the boxes cover is
audio, and left alone.

The clean summary resolves genres ("(13)", "13", "(4)Eurodisco", "(RX)",
"(CR)" and plain text), splits "3/12" into number and total, builds a date
from TDRC, or from TYER and TDAT, and turns a POPM rating into stars on the
scale Windows Media Player writes. For MP4 it takes title, artist, album
artist, album, grouping, composer, genre (`©gen`, else the `gnre` number,
which is the ID3v1 number plus one), date and year from `©day`, track and
disc with totals, BPM from `tmpo`, compilation, comment, a key from the
free-form `initialkey`, the number of covers, and whether there are lyrics.
`rtng` is the content advisory, shown in the frames, not a star rating.

## How it is built

The tag model is Roc; the host is Go.

- `Bytes.roc` reads numbers and text out of tag bytes, for every parser.
- `Model.roc` declares the tag model every reader shares: the kind of tag,
  its frames and their bodies, and the clean record, with the helpers that
  build it (positions, years, stars, the empty record). Fields that derive from
  others (year from date, stars from rating) are not stored.
- `Tags.roc` picks the reader for a region by its magic, and writes tags out
  as JSON for the host.
- `Id3.roc` parses one ID3 region (ID3v2, Enhanced TAG or ID3v1) (bytes in) into typed tags and frames and
  the clean record, and writes them out as JSON. `Ape.roc` and `Lyrics3.roc`
  parse APE and Lyrics3 regions into the same shape. `JsonOut.roc` escapes and
  assembles the JSON; `Names.roc` holds the genre, picture type and
  ID3v2.2 frame ID tables. Bad input never crashes it: every read is
  bounds-checked, and a bad frame becomes a warning on that frame.
- `Flac.roc` does the same for a FLAC metadata section, and `Mp4.roc` for an
  MP4 file's `moov` box.
- `host/` is the Go program. It finds the metadata regions in a file (never
  the audio), hands each one to Roc, decodes the JSON into typed structs, and prints text or JSON.
  `host/roc_runtime.c` holds the Roc runtime symbols and the one call into
  Roc.

JSON is the boundary between Roc and Go for now: one Roc function,
`List(U8) -> Str`, keeps the C interface to a single call. The JSON output
is the parser's own, with each tag's offset in the file added.

## Building

Needs Roc 0.1.0 (with its source at `~/src/roc` for the C glue spec) and Go.

    ./build.sh

It checks and tests the Roc code, regenerates `glue/roc_platform_abi.h`,
builds `lib/<target>/libapp.a`, builds `./tags`, and runs the Go tests.

## Tests

- `roc test Ape.roc`, `roc test Lyrics3.roc`: headers, footers, item types
  and damaged tags.
- `roc test Id3.roc`: byte-level fixtures for each version, text encodings,
  genre references, unsynchronization and damaged tags.
- `roc test Flac.roc`: metadata blocks, comments, pictures and damaged
  lengths.
- `roc test Mp4.roc`: synthetic moov boxes for every item kind and each
  census case.
- `cd host && go test`: builds synthetic files with every kind of tag in one
  file, MP4 files (moov before and after mdat, ID3 tags around it, an ID3v1
  look-alike inside mdat, a broken box), damaged and untagged files, and checks the whole command, JSON and
  text output, including that control characters in tags never reach the
  terminal and that every Roc allocation is released.

All fixtures are synthetic.

## Not yet

- Writing tags.
- Decompressing compressed frames, and reading frames such as USER, SYLT,
  ETCO, RVA2 and CHAP beyond the preview.
- Other tag formats: Vorbis comments in Ogg files.
- Extracting APE cover art, and decoding base64 pictures held in Vorbis comments.
- Repairing text that is double-encoded or in the wrong encoding.
- In MP4: QuickTime metadata (moov/meta with keys) and QuickTime text items
  directly in udta, which a warning names when present; track-level udta and
  chapters. Star ratings are not in MP4 files; iTunes keeps them in its
  library.
