app [target] {
	star: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.8.0/BUNcJDHxCd7xLVSe3WBioyXqR6tm1MqXwzwGgtnmqK43.tar.zst",
	tags: "../main.roc",
}

# Fuzz targets for the parsers: whatever bytes arrive, they never crash and
# what they write is JSON. See fuzz/README.md for running them.

import star.Fuzz
import star.Solve
import tags.Audio
import tags.Model
import tags.Mpeg
import tags.Tags
import JsonCheck

target = Fuzz.suite([tag_target, mpeg_target])

# Tag regions

## Any tag region, through the dispatcher the host calls: never a crash, and
## the JSON parses. The cover is read too, as `--cover` does. Each kind of
## tag is a goal, so a run says which kinds it reached. Enhanced TAG has no
## seed; Lyrics3 needs one, as the fuzzer doesn't come up with its magic.
tag_target = Fuzz.from_bytes!({
	name: "tags",
	examples: [
		seed("id3v2.3", id3(3, frame23("TIT2", [0].concat("Title".to_utf8())).concat(frame23("APIC", apic)))),
		seed("id3v2.4", id3(4, frame24("TPE1", [3].concat("Artist".to_utf8())).concat(frame24("TXXX", [3].concat("key\u(00)value".to_utf8()))))),
		seed("id3v2.2", id3(2, frame22("TT2", [1, 0xFF, 0xFE, 'T', 0, 'i', 0]))),
		seed("id3v1", id3v1),
		seed("ape", ape),
		seed("flac", flac),
		seed("mp4", mp4),
		seed("lyrics3", lyrics3),
	],
	test!: |b| {
		json = Tags.parse(b)
		if !JsonCheck.valid(json) crash "the tag's JSON does not parse"
		_ = Tags.cover(b)
		Fuzz.mark!(Tags.kind_name(Tags.read(b).kind))
		0
	},
}).with_goals(["id3v2", "id3v1", "id3v1-enhanced", "ape", "lyrics3", "flac", "mp4"])

## A seed kept as its bytes, which the fuzzer mutates as they are.
seed : Str, List(U8) -> Fuzz.Example(List(U8))
seed = |name, bytes| Fuzz.saved({ name, revision: "1", bytes })

## `n` in `len` bytes, at most 4, big-endian or little-endian.
be : U64, U64 -> List(U8)
be = |n, len| shifted(n, [24, 16, 8, 0].drop_first(4 - len))

le : U64, U64 -> List(U8)
le = |n, len| shifted(n, [0, 8, 16, 24].take_first(len))

## The bytes of `n` shifted down by each of `shifts`.
shifted : U64, List(U8) -> List(U8)
shifted = |n, shifts| shifts.map(|k| U64.shr_zf_wrap(n, k).to_u8_wrap())

## Seven bits a byte, as ID3v2 sizes are stored.
syncsafe : U64 -> List(U8)
syncsafe = |n| [21, 14, 7, 0].map(|k| U64.bitwise_and(U64.shr_zf_wrap(n, k), 0x7F).to_u8_wrap())

id3 : U8, List(U8) -> List(U8)
id3 = |major, frames| "ID3".to_utf8().concat([major, 0, 0]).concat(syncsafe(frames.len())).concat(frames)

frame22 : Str, List(U8) -> List(U8)
frame22 = |id, body| id.to_utf8().concat(be(body.len(), 3)).concat(body)

frame23 : Str, List(U8) -> List(U8)
frame23 = |id, body| id.to_utf8().concat(be(body.len(), 4)).concat([0, 0]).concat(body)

frame24 : Str, List(U8) -> List(U8)
frame24 = |id, body| id.to_utf8().concat(syncsafe(body.len())).concat([0, 0]).concat(body)

## A front cover: Latin-1, its MIME type, picture type 3, no description,
## then a PNG signature.
apic : List(U8)
apic = [0].concat("image/png".to_utf8()).concat([0, 3, 0]).concat([0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A])

padded : Str, U64 -> List(U8)
padded = |s, len| s.to_utf8().concat(List.repeat(0, len)).take_first(len)

## ID3v1.1: title, artist, album, year, a comment with the track in its last
## byte, the genre.
id3v1 : List(U8)
id3v1 = "TAG".to_utf8().concat(padded("Title", 30)).concat(padded("Artist", 30)).concat(padded("Album", 30)).concat(padded("1999", 4)).concat(padded("Comment", 28)).concat([0, 7, 17])

## An APE v2 tag without a header: one item, then the footer.
ape : List(U8)
ape = {
	value = "Title".to_utf8()
	items = le(value.len(), 4).concat(le(0, 4)).concat("Title".to_utf8()).concat([0]).concat(value)
	footer = "APETAGEX".to_utf8().concat(le(2000, 4)).concat(le(items.len() + 32, 4)).concat(le(1, 4)).concat(le(0, 4)).concat(List.repeat(0, 8))
	items.concat(footer)
}

## FLAC metadata: STREAMINFO, then the last block, a Vorbis comment.
flac : List(U8)
flac = {
	info = be(4096, 2).concat(be(4096, 2)).concat(List.repeat(0, 6)).concat([0x0A, 0xC4, 0x42, 0xF0, 0, 0, 0, 100]).concat(List.repeat(0, 16))
	comment_text = "TITLE=Title".to_utf8()
	vendor = "reference libFLAC".to_utf8()
	comment = le(vendor.len(), 4).concat(vendor).concat(le(1, 4)).concat(le(comment_text.len(), 4)).concat(comment_text)
	"fLaC".to_utf8().concat([0]).concat(be(info.len(), 3)).concat(info).concat([0x84]).concat(be(comment.len(), 3)).concat(comment)
}

## A Lyrics3 v2 tag: one field, then its size and the end magic.
lyrics3 : List(U8)
lyrics3 = "LYRICSBEGINLYR00005Title000024LYRICS200".to_utf8()

box : Str, List(U8) -> List(U8)
box = |kind, body| typed_box(kind.to_utf8(), body)

## A box whose four-character type is not ASCII, as an item's `\u(a9)nam`
## is Latin-1.
typed_box : List(U8), List(U8) -> List(U8)
typed_box = |kind, body| be(body.len() + 8, 4).concat(kind).concat(body)

## An MP4 moov box with a title in its item list.
mp4 : List(U8)
mp4 = {
	title = typed_box([0xA9, 'n', 'a', 'm'], box("data", be(1, 4).concat(be(0, 4)).concat("Title".to_utf8())))
	box("moov", box("udta", box("meta", be(0, 4).concat(box("hdlr", List.repeat(0, 8).concat("mdirappl".to_utf8()).concat(List.repeat(0, 9)))).concat(box("ilst", title)))))
}

# MPEG streams

## The input of `Mpeg.stream`: the first bytes of a stretch of audio, or all
## of it, and the stretch's size. The size is the bytes' length, past it by
## `extra`, or `extra` alone, which may be less, as the host's 4 KB head can
## run past a short stretch. Sizes stay under 2^40 bytes, 1 TB, as real
## files do.
MpegInput : { bytes : List(U8), size : [Sent, Past, Apart], extra : U64, reach : Model.Reach }

## How a fuzz input holds an `MpegInput`: a byte whose low bit is set when
## the bytes are all of the stretch and whose next two bits pick the size,
## then `extra` in 5 bytes, big-endian, then the bytes. The raw layout keeps
## seeds plain bytes, which the fuzzer mutates directly.
mpeg_input : List(U8) -> Try(MpegInput, [Short])
mpeg_input = |input| match input {
	[mode, a, b, c, d, e, .. as bytes] => {
		size = match U8.shr_zf_wrap(mode, 1) % 4 {
			0 => Sent
			1 => Past
			_ => Apart
		}
		extra = [a, b, c, d, e].fold(0, |n, x| n * 256 + x.to_u64())
		Ok({ bytes, size, extra, reach: if (mode % 2 == 1) Whole else Start })
	}
	_ => Err(Short)
}

audio_size : MpegInput -> U64
audio_size = |i| match i.size {
	Sent => i.bytes.len()
	Past => i.bytes.len() + i.extra
	Apart => i.extra
}

## An MPEG stream's start: never a crash, and when a stream is found, its
## length variant fits the reach, a walk accounts for no more bytes than
## were sent, a walk with frames has a length, and the JSON parses. Each
## length variant is a goal; `Miscounted` and `WalkedMiscounted` have no
## seed.
mpeg_target = Fuzz.from_bytes!({
	name: "mpeg",
	examples: [
		mpeg_seed("cbr start", frames_128(4), Start),
		mpeg_seed("cbr whole", frames_128(4), Whole),
		mpeg_seed("junk whole", [1, 2, 3].concat(frames_128(3)).concat([0xFF, 0xFB, 0x90]), Whole),
		mpeg_seed("xing whole", xing.concat(frames_128(3)), Whole),
		mpeg_seed("xing start", xing.concat(frames_128(3)), Start),
		mpeg_seed("vbri whole", vbri.concat(frames_128(3)), Whole),
		mpeg_seed("mpeg2 mono", List.repeat([0xFF, 0xF3, 0x84, 0xC0].concat(List.repeat(0, 188)), 3).join(), Whole),
		mpeg_seed("layer1", List.repeat([0xFF, 0xFF, 0x90, 0x00].concat(List.repeat(0, 308)), 3).join(), Whole),
	],
	test!: |input| match mpeg_input(input) {
		Ok(i) => {
			match Mpeg.stream(audio_size(i), i.bytes, i.reach) {
				Ok(s) => {
					if !fits_reach(s.length, i.reach) crash "the length does not fit the reach"
					if !walk_within(s.length, i.bytes.len()) crash "the walk counts more bytes than were sent"
					if !walk_has_length(s) crash "a walk with frames has no length"
					if !JsonCheck.valid(Audio.to_json(Mpeg(s))) crash "the audio JSON does not parse"
					Fuzz.mark!(length_name(s.length))
					0
				}
				Err(_) => 0
			}
		}
		Err(_) => 1
	},
}).with_goals(["counted", "sized", "walked", "miscounted", "walked-miscounted"])

length_name : Model.MpegLength -> Str
length_name = |length| match length {
	Counted(_) => "counted"
	Sized(_) => "sized"
	Walked(_) => "walked"
	Miscounted(_) => "miscounted"
	WalkedMiscounted(_) => "walked-miscounted"
}

## A seed whose size is the bytes' length.
mpeg_seed : Str, List(U8), Model.Reach -> Fuzz.Example(List(U8))
mpeg_seed = |name, bytes, r| seed(name, [if (r == Whole) 1 else 0, 0, 0, 0, 0, 0].concat(bytes))

## A walk happens only when all of the audio was sent, and a size alone
## gives the length only when it wasn't.
fits_reach : Model.MpegLength, Model.Reach -> Bool
fits_reach = |length, r| match (length, r) {
	(Walked(_), Whole) | (WalkedMiscounted(_), Whole) | (Counted(_), _) => True
	(Sized(_), Start) | (Miscounted(_), Start) => True
	_ => False
}

## A walk's frames, skipped bytes and tail lie in the bytes sent.
walk_within : Model.MpegLength, U64 -> Bool
walk_within = |length, sent| match length {
	Walked(w) | WalkedMiscounted({ walk: w, .. }) => {
		tail = match w.tail {
			Clean => 0
			Junk(n) | Cut(n) => n
		}
		w.bytes + w.skipped + tail <= sent
	}
	_ => True
}

## A walk that counted frames gives a length of at least a millisecond: a
## frame holds at least 384 samples at no more than 48 kHz, 8 ms.
walk_has_length : Model.MpegStream -> Bool
walk_has_length = |s| match s.length {
	Walked({ frames, .. }) | WalkedMiscounted({ walk: { frames, .. }, .. }) if frames > 0 => match Mpeg.duration(s) {
		Ok(d) => Model.Duration.millis(d) > 0
		Err(_) => False
	}
	_ => True
}

## `n` frames of MPEG-1 layer III at 128 kbps, 44.1 kHz, 417 bytes each.
frames_128 : U64 -> List(U8)
frames_128 = |n| List.repeat([0xFF, 0xFB, 0x90, 0x40].concat(List.repeat(0, 413)), n).join()

## A 417-byte frame starting with `start`.
to_frame : List(U8) -> List(U8)
to_frame = |start| start.concat(List.repeat(0, 417)).take_first(417)

## A Xing frame counting 3 frames and their bytes, with a seek table, a
## quality and a LAME tag after it.
xing : List(U8)
xing = to_frame([0xFF, 0xFB, 0x90, 0x40].concat(List.repeat(0, 32)).concat("Xing".to_utf8()).concat(be(15, 4)).concat(be(3, 4)).concat(be(4 * 417, 4)).concat(List.repeat(0, 104)).concat("LAME3.100".to_utf8()).concat(List.repeat(0, 12)).concat([0x24, 0x03, 0xE8]))

## A VBRI frame counting 3 frames and their bytes.
vbri : List(U8)
vbri = to_frame([0xFF, 0xFB, 0x90, 0x40].concat(List.repeat(0, 32)).concat("VBRI".to_utf8()).concat(List.repeat(0, 6)).concat(be(4 * 417, 4)).concat(be(3, 4)))

# The seeds reach their parsers: each reads with no warning and a title or
# artist, and each MPEG seed is a stream.
expect reads_title(id3(3, frame23("TIT2", [0].concat("Title".to_utf8()))))
expect reads_title(id3v1)
expect reads_title(ape)
expect reads_title(flac)
expect reads_title(mp4)
expect Tags.read(lyrics3).kind == Lyrics3(V2)
expect Tags.read(lyrics3).warnings.is_empty()
expect Tags.cover(id3(3, frame23("APIC", apic))).len() == 8
expect [frames_128(4), xing.concat(frames_128(3)), vbri.concat(frames_128(3))].all(|b| Mpeg.stream(b.len(), b, Whole).is_ok())
expect Mpeg.stream(1000, List.repeat([0xFF, 0xF3, 0x84, 0xC0].concat(List.repeat(0, 188)), 3).join(), Start).is_ok()
expect Mpeg.stream(1000, List.repeat([0xFF, 0xFF, 0x90, 0x00].concat(List.repeat(0, 308)), 3).join(), Start).is_ok()
expect match Mpeg.stream(2000, xing.concat(frames_128(3)), Start) {
	Ok({ length: Counted({ frames: 3, .. }), encoder: Known("LAME3.100"), .. }) => True
	_ => False
}
expect match Mpeg.stream(2000, vbri.concat(frames_128(3)), Start) {
	Ok({ length: Counted({ info: Vbri, frames: 3, .. }), .. }) => True
	_ => False
}

reads_title : List(U8) -> Bool
reads_title = |b| {
	t = Tags.read(b)
	t.warnings.is_empty() and t.clean.title == Known("Title")
}

# Proofs

# The average bit rate of what an info frame counts never overflows or
# divides by zero, for every frame count its 32 bits can give but 0, which
# `Mpeg.stream` refuses, every byte count up to 1 TB (its 32 bits, or the
# audio's size), and every frame's samples and sample rate. About a second
# on the default backend; --opt=speed spends some 80 s compiling Solve.
expect Solve.prove(
	{
		bytes: Solve.uint_in(64, 0, 1_099_511_627_776),
		frames: Solve.uint_in(64, 1, 4_294_967_295),
		samples: Solve.uint_in(64, 384, 1152),
		sample_rate: Solve.uint_in(64, 8000, 48000),
	}.Solve,
	|v| Mpeg.average_rate(v.bytes, v.frames, v.samples, v.sample_rate).gte(0),
) == Ok(Proved)
