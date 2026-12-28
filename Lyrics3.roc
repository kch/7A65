## Reads one Lyrics3 tag region into a tag with the same shape as `Id3.read`
## gives.
##
## Version 1 is "LYRICSBEGIN", the lyrics, "LYRICSEND". Version 2 is
## "LYRICSBEGIN", fields, a 6-digit size and "LYRICS200", where a field is a
## 3-character ID, a 5-digit size and the data. Text is Latin-1.

import Bytes
import Model

Lyrics3 :: [].{

	## The signatures that start a tag and end each version of it
	## (id3.org/Lyrics3 and id3.org/Lyrics3v2).
	begin_magic : List(U8)
	begin_magic = "LYRICSBEGIN".to_utf8()

	v1_end_magic : List(U8)
	v1_end_magic = "LYRICSEND".to_utf8()

	v2_end_magic : List(U8)
	v2_end_magic = "LYRICS200".to_utf8()

	## The digits in version 2's size field, before the end signature.
	size_len : U64
	size_len = 6

	## The lengths of a version 2 field's ID and size, which come before its data.
	field_id_len : U64
	field_id_len = 3

	field_size_len : U64
	field_size_len = 5

	read = |bytes| {
		n = bytes.len()
		begin = Lyrics3.begin_magic.len()
		v1 = n >= begin + Lyrics3.v1_end_magic.len() and bytes.ends_with(Lyrics3.v1_end_magic)
		if v1 return Lyrics3.read_v1(bytes)
		footer = Lyrics3.size_len + Lyrics3.v2_end_magic.len()
		v2 = n >= begin + footer and bytes.ends_with(Lyrics3.v2_end_magic)
		end = if (v2) n - footer else n
		# Used only when v2 holds; sat_sub keeps a shorter region from underflowing.
		size_field = bytes.sublist({ start: Bytes.sat_sub(n, footer), len: Lyrics3.size_len })
		fields = Lyrics3.read_fields(bytes.sublist({ start: begin, len: Bytes.sat_sub(end, begin) }))
		size_warning = match (v2, Model.decimal(size_field)) {
			(False, _) => ["no LYRICS200 or LYRICSEND at the end"]
			(_, Ok(declared)) if declared == end => []
			_ => ["tag says ${Lyrics3.size_text(size_field)} bytes, region holds ${end.to_str()}"]
		}
		{
			kind: Lyrics3(V2),
			size: n,
			flags: [],
			warnings: size_warning.concat(fields.warnings),
			frames: fields.read.map(Lyrics3.frame_of),
			clean: Lyrics3.clean(fields.read.map(|f| { id: f.id, value: f.value })),
		}
	}

	## Version 1: the lyrics between "LYRICSBEGIN" and "LYRICSEND", both of
	## which the region holds.
	read_v1 = |bytes| {
		begin = Lyrics3.begin_magic.len()
		lyrics = bytes.sublist({ start: begin, len: bytes.len() - begin - Lyrics3.v1_end_magic.len() })
		{
			kind: Lyrics3(V1),
			size: bytes.len(),
			flags: [],
			warnings: [],
			frames: [{ id: "LYR", offset: begin, size: lyrics.len(), flags: [], warnings: [], encoding: Known(Latin1), body: Text([Model.plain(Bytes.latin1(lyrics))]) }],
			clean: Lyrics3.clean([{ id: "LYR", value: Bytes.latin1(lyrics) }]),
		}
	}

	## The version 2 fields in `d`, up to the first one that can't be read.
	read_fields = |d| {
		n = d.len()
		var $pos = 0
		var $read = []
		header = Lyrics3.field_id_len + Lyrics3.field_size_len
		# The fields start after "LYRICSBEGIN".
		begin = Lyrics3.begin_magic.len()
		while $pos < n {
			match Model.decimal(d.sublist({ start: $pos + Lyrics3.field_id_len, len: Lyrics3.field_size_len })) {
				Ok(size) if $pos + header <= n => {
					room = n - ($pos + header)
					value = Bytes.latin1(d.sublist({ start: $pos + header, len: U64.min(size, room) }))
					notes = if (size > room) ["field says ${size.to_str()} bytes, ${room.to_str()} left in tag"] else []
					$read = $read.append({ id: Bytes.latin1(d.sublist({ start: $pos, len: Lyrics3.field_id_len })), offset: begin + $pos + header, size, value, notes })
					$pos = $pos + header + size
				}
				_ => return { read: $read, warnings: ["unreadable field at byte ${($pos + begin).to_str()}, rest of tag skipped"] }
			}
		}
		{ read: $read, warnings: [] }
	}

	## The frame for one version 2 field.
	frame_of = |f| { id: f.id, offset: f.offset, size: f.size, flags: [], warnings: f.notes, encoding: Known(Latin1), body: Text([Model.plain(f.value)]) }

	## The tag's size field as written, for warnings.
	size_text : List(U8) -> Str
	size_text = |b| Str.from_utf8_lossy(b)

	clean = |fields| {
		get = |id|
			fields
				.keep_if(|f| f.id == id)
				.map(|f| f.value.trim())
				.find_first(|v| v != "")
				.map_ok(|v| Known(v)) ?? Missing
		{
			..Model.empty_clean,
			title: get("ETT"),
			artist: get("EAR"),
			album: get("EAL"),
			lyrics: get("LYR") != Missing,
		}
	}
}

# Tests. Fixtures are built here from synthetic text.

# Version 2: every field is a frame, and the extended fields fill the record.
expect {
	pad = |v, width| {
		s = v.to_str()
		Str.repeat("0", width - s.count_utf8_bytes()).concat(s)
	}
	field = |id, value| id.concat(pad(value.count_utf8_bytes(), 5)).concat(value)
	body = "LYRICSBEGIN"
		.concat(field("IND", "10"))
		.concat(field("LYR", "la la\r\nla"))
		.concat(field("EAL", "Sample Album"))
		.concat(field("EAR", "Sample Artist"))
		.concat(field("ETT", "Sample Title"))
	t = Lyrics3.read(body.concat(pad(body.count_utf8_bytes(), 6)).concat("LYRICS200").to_utf8())
	t.kind == Lyrics3(V2)
		and t.warnings == []
		and t.frames.map(|f| f.id) == ["IND", "LYR", "EAL", "EAR", "ETT"]
		and t.frames.all(|f| f.encoding == Known(Latin1))
		and t.clean.album == Known("Sample Album")
		and t.clean.artist == Known("Sample Artist")
		and t.clean.title == Known("Sample Title")
		and t.clean.lyrics
}

expect {
	t = Lyrics3.read("LYRICSBEGINla laLYRICSEND".to_utf8())
	t.kind == Lyrics3(V1) and t.frames.map(|f| f.size) == [5] and t.frames.map(|f| f.encoding) == [Known(Latin1)] and t.clean.lyrics
}

# A field with a bad size ends the fields with a warning.
expect {
	t = Lyrics3.read("LYRICSBEGINETT00002hiLYRxxxxx000029LYRICS200".to_utf8())
	t.clean.title == Known("hi") and t.frames.len() == 1 and t.warnings != []
}

expect Lyrics3.read("LYRICSBEGIN".to_utf8()).frames.len() == 0
expect Lyrics3.read("LYRICSBEGINLYR99999x".to_utf8()).frames.len() == 1
