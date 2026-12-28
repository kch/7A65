## Invariants of the fixed tables and layouts the parsers read by: bit
## rates, flag bits, field offsets, name tables. Top-level constants are
## evaluated at compile time, and a `crash` in one is a compile error, so
## `roc check Checks.roc` (run by build.sh) fails on a table that breaks
## one, naming every problem found. Nothing imports this module; it holds
## no code the tool runs.

import Ape
import Bytes
import Flac
import Id3
import Lyrics3
import Mp4
import Mpeg
import Names
import Traktor

Checks :: [].{}

## Crashes, listing `problems`, unless there are none.
require_none : Str, List(Str) -> {}
require_none = |area, problems| if (problems.is_empty()) {} else crash "Checks, ${area}: ${Str.join_with(problems, "; ")}"

## The problems with a set of masks that should not share a bit.
overlap_problems : Str, List((Str, U64)) -> List(Str)
overlap_problems = |table, masks| masks
	.keep_if(|(name, mask)| masks.any(|(other, other_mask)| other != name and U64.bitwise_and(mask, other_mask) != 0))
	.map(|(name, _)| "${table}.${name} shares a bit with another")

## The problems with a table of flags: each is one bit, and no two are the
## same bit. A zero marks a flag that version doesn't have.
flag_problems : Str, List((Str, U8)) -> List(Str)
flag_problems = |table, flags| {
	present = flags.keep_if(|(_, bit)| bit != 0).map(|(name, bit)| (name, bit.to_u64()))
	not_one_bit = present
		.keep_if(|(_, bit)| U64.bitwise_and(bit, bit - 1) != 0)
		.map(|(name, bit)| "${table}.${name} is ${bit.to_str()}, not one bit")
	not_one_bit.concat(overlap_problems(table, present))
}

## The problems with a layout whose fields fill it from `from` to `size`
## in order, each starting where the one before it ends.
tiling_problems : Str, U64, U64, List((Str, Id3.Span)) -> List(Str)
tiling_problems = |layout, from, size, fields| {
	walked = fields.fold({ end: from, problems: [] }, |state, (name, span)| {
		problems = if (span.at == state.end) state.problems else state.problems.append("${layout}.${name} starts at ${span.at.to_str()}, not ${state.end.to_str()}")
		{ end: span.at + span.len, problems }
	})
	if (walked.end == size) walked.problems else walked.problems.append("${layout} ends at ${walked.end.to_str()}, not ${size.to_str()}")
}

## A problem when `ok` is false.
problem_if_not : Bool, Str -> List(Str)
problem_if_not = |ok, problem| if (ok) [] else [problem]

## Whether each number in `xs` is above the one before it.
rising : List(U64) -> Bool
rising = |xs| xs.fold_until(0, |last, x| if (x > last) Continue(x) else Break(U64.highest)) != U64.highest

# MPEG audio (ISO 11172-3, ISO 13818-3)

mpeg_tables : {}
mpeg_tables = {
	rows = |name, table| {
		count = problem_if_not(table.len() == 3, "${name} has ${table.len().to_str()} rows, not 3 (layers I to III)")
		widths = table.keep_if(|row| row.len() != 14).map(|row| "a ${name} row has ${row.len().to_str()} bit rates, not 14")
		order = problem_if_not(table.all(rising), "a ${name} row does not rise")
		count.concat(widths).concat(order)
	}
	rates = problem_if_not(Mpeg.mpeg1_rates == [44100, 48000, 32000], "mpeg1_rates is not 44100, 48000, 32000")
	require_none("MPEG tables", rows("mpeg1_kbps", Mpeg.mpeg1_kbps).concat(rows("mpeg2_kbps", Mpeg.mpeg2_kbps)).concat(rates))
}

## Each header field's bits in place in its byte.
mpeg_fields : {}
mpeg_fields = {
	placed = |bits| U64.shl_wrap(bits.mask.to_u64(), bits.shift)
	bytes = [
		("byte 1", [("version_bits", Mpeg.version_bits), ("layer_bits", Mpeg.layer_bits)]),
		("byte 2", [("bitrate_bits", Mpeg.bitrate_bits), ("rate_bits", Mpeg.rate_bits), ("padding_bits", Mpeg.padding_bits)]),
		("byte 3", [("mode_bits", Mpeg.mode_bits), ("emphasis_bits", Mpeg.emphasis_bits)]),
	]
	problems = bytes.join_map(|(byte, fields)| {
		masks = fields.map(|(name, bits)| (name, placed(bits)))
		outside = masks.keep_if(|(_, mask)| mask > 255).map(|(name, _)| "${name} runs past its byte")
		outside.concat(overlap_problems("Mpeg ${byte}", masks))
	})
	require_none("MPEG header fields", problems)
}

## Frames whose numbers the standards give: a header, then its bit rate,
## sample rate, samples per frame and length in bytes.
mpeg_frames : {}
mpeg_frames = {
	frames = [
		("MPEG-1 layer III 128 kbps 44.1 kHz", [0xFF, 0xFB, 0x90, 0x00], 128, 44100, 1152, 417),
		("MPEG-1 layer III 128 kbps 44.1 kHz padded", [0xFF, 0xFB, 0x92, 0x00], 128, 44100, 1152, 418),
		("MPEG-1 layer III 320 kbps 48 kHz", [0xFF, 0xFB, 0xE4, 0x00], 320, 48000, 1152, 960),
		("MPEG-1 layer II 192 kbps 44.1 kHz", [0xFF, 0xFD, 0xA0, 0x00], 192, 44100, 1152, 626),
		("MPEG-1 layer I 384 kbps 48 kHz", [0xFF, 0xFF, 0xC4, 0x00], 384, 48000, 384, 384),
		("MPEG-2 layer III 64 kbps 22.05 kHz", [0xFF, 0xF3, 0x80, 0x00], 64, 22050, 576, 208),
		("MPEG-2.5 layer III 8 kbps 8 kHz", [0xFF, 0xE3, 0x18, 0x00], 8, 8000, 576, 72),
	]
	problems = frames.join_map(|(name, bytes, kbps, rate, samples, len)| match Mpeg.header(bytes, 0) {
		Ok(h) => {
			read = (h.kbps, h.sample_rate, Mpeg.samples_per_frame(h), Mpeg.frame_len(h))
			problem_if_not(read == (kbps, rate, samples, len), "${name} reads as ${h.kbps.to_str()} kbps, ${h.sample_rate.to_str()} Hz, ${Mpeg.samples_per_frame(h).to_str()} samples, ${Mpeg.frame_len(h).to_str()} bytes")
		}
		Err(_) => ["${name} is not read as a header"]
	})
	require_none("MPEG frames", problems)
}

# ID3v2 (id3.org ID3v2.3 section 3.3, ID3v2.4 section 4.1)

id3_flags : {}
id3_flags = {
	frame_bits = |table, bits| {
		status = flag_problems("${table} status", [
			("discard_on_tag_change", bits.discard_on_tag_change),
			("discard_on_file_change", bits.discard_on_file_change),
			("read_only", bits.read_only),
		])
		format = flag_problems("${table} format", [
			("grouped", bits.grouped),
			("compressed", bits.compressed),
			("encrypted", bits.encrypted),
			("unsync", bits.unsync),
			("length_given", bits.length_given),
		])
		status.concat(format)
	}
	t = Id3.tag_bits
	v22 = flag_problems("tag_bits (2.2)", [("unsync", t.unsync), ("v22_compressed", t.v22_compressed)])
	later = flag_problems("tag_bits (2.3, 2.4)", [("unsync", t.unsync), ("extended_header", t.extended_header), ("experimental", t.experimental), ("footer", t.footer)])
	require_none("ID3v2 flags", frame_bits("v23_bits", Id3.v23_bits).concat(frame_bits("v24_bits", Id3.v24_bits)).concat(v22).concat(later))
}

## A frame header is its ID, a size as wide as the ID, and from ID3v2.3 on
## two bytes of flags.
id3_frame_header : {}
id3_frame_header = {
	problems = [2, 3, 4].join_map(|major| {
		flags = if (major == 2) 0 else 2
		problem_if_not(Id3.frame_header(major) == Id3.frame_id_len(major) * 2 + flags, "ID3v2.${major.to_str()} frame header is ${Id3.frame_header(major).to_str()} bytes")
	})
	require_none("ID3v2 frame header", problems.concat(problem_if_not(Id3.tag_header == 10, "the tag header is not 10 bytes")))
}

# ID3v1 and Enhanced TAG (id3.org/ID3v1)

id3v1_layout : {}
id3v1_layout = {
	at = Id3.v1_layout
	v10 = tiling_problems("v1_layout", 0, at.size, [
		("magic", { at: 0, len: Id3.tag_magic.len() }),
		("title", at.title),
		("artist", at.artist),
		("album", at.album),
		("year", at.year),
		("comment", at.comment),
		("genre_at", { at: at.genre_at, len: 1 }),
	])
	v11 = tiling_problems("v1_layout (1.1)", at.comment.at, at.size, [
		("v11_comment_len", { at: at.comment.at, len: at.v11_comment_len }),
		("zero_at", { at: at.zero_at, len: 1 }),
		("track_at", { at: at.track_at, len: 1 }),
		("genre_at", { at: at.genre_at, len: 1 }),
	])
	require_none("ID3v1 layout", v10.concat(v11).concat(problem_if_not(at.size == 128, "an ID3v1 tag is not 128 bytes")))
}

enhanced_layout : {}
enhanced_layout = {
	at = Id3.enhanced_layout
	problems = tiling_problems("enhanced_layout", 0, at.size, [
		("magic", { at: 0, len: Id3.enhanced_magic.len() }),
		("title", at.title),
		("artist", at.artist),
		("album", at.album),
		("speed_at", { at: at.speed_at, len: 1 }),
		("genre", at.genre),
		("start", at.start),
		("end", at.end),
	])
	require_none("Enhanced TAG layout", problems.concat(problem_if_not(at.size == 227, "an Enhanced TAG is not 227 bytes")))
}

# APE (APEv2 specification, "APE Tags Header")

## The header: the signature, four 32-bit numbers, 8 reserved bytes.
ape_block : {}
ape_block = {
	b = Ape.block
	layout = tiling_problems("Ape.block", 0, b.size, [
		("magic", { at: 0, len: Ape.magic.len() }),
		("version_at", { at: b.version_at, len: 4 }),
		("size_at", { at: b.size_at, len: 4 }),
		("count_at", { at: b.count_at, len: 4 }),
		("flags_at", { at: b.flags_at, len: 4 }),
		("reserved", { at: b.flags_at + 4, len: 8 }),
	])
	bits = problem_if_not(Ape.is_header_bit < 32 and Ape.read_only_bit < 32, "an APE flag bit is past bit 31")
	require_none("APE header", layout.concat(bits).concat(problem_if_not(b.size == 32, "the APE header is not 32 bytes")))
}

# FLAC (RFC 9639 sections 8.1 and 8.2)

flac_constants : {}
flac_constants = {
	header_byte = [
		problem_if_not(U8.bitwise_and(Flac.last_block_bit, Flac.type_mask) == 0, "last_block_bit and type_mask share a bit"),
		problem_if_not(U8.bitwise_or(Flac.last_block_bit, Flac.type_mask) == 0xFF, "last_block_bit and type_mask leave a bit out"),
		problem_if_not(Flac.invalid_type == Flac.type_mask, "invalid_type is not the highest type"),
		problem_if_not(Flac.block_header == 1 + 3, "a block header is not a byte and a 24-bit length"),
		problem_if_not(Flac.magic.len() == 4, "the FLAC signature is not 4 bytes"),
	].join()
	# Block sizes (2 + 2), frame sizes (3 + 3), the packed numbers from
	# byte 10 (20 + 3 + 5 + 36 bits), then the MD5 signature (16).
	streaminfo = problem_if_not(Flac.streaminfo_len == 2 + 2 + 3 + 3 + (20 + 3 + 5 + 36) // 8 + 16, "STREAMINFO is not 34 bytes")
	require_none("FLAC", header_byte.concat(streaminfo))
}

# MP4 (ISO 14496-12, ISO 14496-1)

mp4_constants : {}
mp4_constants = {
	boxes = [
		problem_if_not(Mp4.box_header == 4 + 4, "a box header is not a size and a type"),
		problem_if_not(Mp4.large_box_header == Mp4.box_header + 8, "a large box header is not a box header and a 64-bit size"),
		problem_if_not(Mp4.full_box_len == 1 + 3, "a full box does not start with a version and 3 bytes of flags"),
		problem_if_not(Mp4.handler_at == Mp4.full_box_len + 4, "an hdlr's handler type is not after its version, flags and predefined field"),
		problem_if_not(Mp4.stsd_entries_at == Mp4.full_box_len + 4, "an stsd's entries are not after its version, flags and count"),
		problem_if_not(Mp4.data_header == 1 + 3 + 4, "a data box header is not a zero byte, a type code and a locale"),
		problem_if_not(Mp4.trkn_len == 2 + 2 + 2 + 2 and Mp4.disk_len == 2 + 2 + 2, "trkn or disk data has the wrong usual length"),
	].join()
	# 6 reserved bytes and a data reference index, a version, a revision
	# and a vendor, the channel count, the sample size, a compression ID and
	# a packet size, then the 16.16 sample rate.
	entry = tiling_problems("Mp4 sample entry", 0, Mp4.entry_children_at, [
		("reserved", { at: 0, len: 6 }),
		("data reference index", { at: 6, len: 2 }),
		("entry_version_at", { at: Mp4.entry_version_at, len: 2 }),
		("revision and vendor", { at: Mp4.entry_version_at + 2, len: 6 }),
		("entry_channels_at", { at: Mp4.entry_channels_at, len: 2 }),
		("sample size, compression ID and packet size", { at: Mp4.entry_channels_at + 2, len: 6 }),
		("entry_rate_at", { at: Mp4.entry_rate_at, len: 4 }),
	])
	es = flag_problems("Mp4.es_bits", [("depends", Mp4.es_bits.depends), ("url", Mp4.es_bits.url), ("ocr", Mp4.es_bits.ocr)])
	require_none("MP4", boxes.concat(entry).concat(es))
}

# Traktor cues

## A cue's fields after its name: DISPL_ORDER, TYPE, START, LEN, REPEATS
## and HOTCUE. Before the name come a field that is always 1 and the name's
## length.
traktor_cue : {}
traktor_cue = {
	f = Traktor.cue_fields
	layout = tiling_problems("Traktor cue", 0, Traktor.cue_tail, [
		("DISPL_ORDER", { at: 0, len: 4 }),
		("kind", { at: f.kind, len: 4 }),
		("start", { at: f.start, len: 8 }),
		("length", { at: f.length, len: 8 }),
		("REPEATS", { at: f.length + 8, len: 4 }),
		("hotcue", { at: f.hotcue, len: 4 }),
	])
	before_name = problem_if_not(Traktor.min_cue == 4 + 4 + Traktor.cue_tail, "min_cue is not the two words before the name and the fields after it")
	require_none("Traktor cue", layout.concat(before_name))
}

# Names and signatures

name_tables : {}
name_tables = {
	v22_ids = Names.v22_ids.map(|(old, _)| old)
	problems = [
		problem_if_not(Names.genres.len() == 192, "genres has ${Names.genres.len().to_str()} names, not 192 (Winamp's 0 to 191)"),
		problem_if_not(Names.genre(Id3.no_genre) == Err(NotFound), "no_genre names a genre"),
		problem_if_not(Names.genres.all(|g| Names.genres.count_if(|other| other == g) == 1), "a genre is listed twice"),
		problem_if_not(Names.pictures.len() == 21, "pictures has ${Names.pictures.len().to_str()} names, not 21 (types 0 to 0x14)"),
		problem_if_not(v22_ids.all(|id| v22_ids.count_if(|other| other == id) == 1), "an ID3v2.2 frame ID is mapped twice"),
		Names.v22_ids
			.keep_if(|(old, new)| old.count_utf8_bytes() != Id3.frame_id_len(2) or new.count_utf8_bytes() != Id3.frame_id_len(3) or !Id3.valid_id(old.to_utf8()) or !Id3.valid_id(new.to_utf8()))
			.map(|(old, new)| "${old} to ${new} is not a 3 to 4 character frame ID"),
	].join()
	require_none("name tables", problems)
}

signatures : {}
signatures = {
	problems = [
		problem_if_not(Id3.enhanced_magic.starts_with(Id3.tag_magic), "the Enhanced TAG signature does not start with TAG"),
		problem_if_not(Lyrics3.v1_end_magic.len() == Lyrics3.v2_end_magic.len(), "the Lyrics3 end signatures differ in length"),
		problem_if_not(Bytes.png_signature.len() == 8, "the PNG signature is not 8 bytes"),
		problem_if_not(Bytes.continuation_mark == Bytes.high_bit and rising([Bytes.lead2_mark.to_u64(), Bytes.lead3_mark.to_u64(), Bytes.lead4_mark.to_u64()]), "the UTF-8 marks are out of order"),
		problem_if_not(Bytes.jpeg_first_restart < Bytes.jpeg_last_restart and Bytes.jpeg_last_restart < Bytes.jpeg_soi, "the JPEG restart markers are out of order"),
	].join()
	require_none("signatures", problems)
}
