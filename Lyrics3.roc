## Reads one Lyrics3 tag region into a tag with the same shape as `Id3.read`
## gives.
##
## Version 1 is "LYRICSBEGIN", the lyrics, "LYRICSEND". Version 2 is
## "LYRICSBEGIN", fields, a 6-digit size and "LYRICS200", where a field is a
## 3-character ID, a 5-digit size and the data. Text is Latin-1.

import Bytes

Lyrics3 :: [].{

	read = |bytes| {
		n = bytes.len()
		v1 = n >= 20 and bytes.sublist({ start: n - 9, len: 9 }) == "LYRICSEND".to_utf8()
		if v1 return Lyrics3.read_v1(bytes)
		v2 = n >= 26 and bytes.sublist({ start: n - 9, len: 9 }) == "LYRICS200".to_utf8()
		end = if (v2) n - 15 else n
		# Used only when v2 holds (26 bytes or more); sat_sub keeps a shorter region from underflowing.
		size_field = bytes.sublist({ start: Bytes.sat_sub(n, 15), len: 6 })
		fields = Lyrics3.read_fields(bytes.sublist({ start: 11, len: Bytes.sat_sub(end, 11) }))
		size_warning =
			if (!v2)
				["no LYRICS200 or LYRICSEND at the end"]
			else if (Lyrics3.digits(size_field) != Ok(end))
				["tag says ${Lyrics3.size_text(size_field)} bytes, region holds ${end.to_str()}"]
			else
				[]
		{
			kind: Lyrics3(V2),
			size: n,
			flags: [],
			warnings: size_warning.concat(fields.warnings),
			frames: fields.read.map(Lyrics3.frame_of),
			clean: Lyrics3.clean(fields.read.map(|f| { id: f.id, value: f.value })),
		}
	}

	## Version 1: the lyrics between "LYRICSBEGIN" and "LYRICSEND", at least 20 bytes.
	read_v1 = |bytes| {
		lyrics = bytes.sublist({ start: 11, len: bytes.len() - 20 })
		{
			kind: Lyrics3(V1),
			size: bytes.len(),
			flags: [],
			warnings: [],
			frames: [{ id: "LYR", size: lyrics.len(), flags: [], warnings: [], body: Text([Bytes.latin1(lyrics)]) }],
			clean: Lyrics3.clean([{ id: "LYR", value: Bytes.latin1(lyrics) }]),
		}
	}

	## The version 2 fields in `d`, up to the first one that can't be read.
	read_fields = |d| {
		n = d.len()
		var $pos = 0
		var $read = []
		while $pos < n {
			match Lyrics3.digits(d.sublist({ start: $pos + 3, len: 5 })) {
				Ok(size) if $pos + 8 <= n => {
					room = n - ($pos + 8)
					value = Bytes.latin1(d.sublist({ start: $pos + 8, len: U64.min(size, room) }))
					notes = if (size > room) ["field says ${size.to_str()} bytes, ${room.to_str()} left in tag"] else []
					$read = $read.append({ id: Bytes.latin1(d.sublist({ start: $pos, len: 3 })), size, value, notes })
					$pos = $pos + 8 + size
				}
				_ => return { read: $read, warnings: ["unreadable field at byte ${($pos + 11).to_str()}, rest of tag skipped"] }
			}
		}
		{ read: $read, warnings: [] }
	}

	## The frame for one version 2 field.
	frame_of = |f| { id: f.id, size: f.size, flags: [], warnings: f.notes, body: Text([f.value]) }

	## A decimal number filling all of `b`.
	## The tag's size field as written, for warnings.
	size_text : List(U8) -> Str
	size_text = |b| Str.from_utf8_lossy(b)

	digits : List(U8) -> Try(U64, [NotDigits])
	digits = |b|
		if (!b.is_empty() and b.all(|x| x >= 0x30 and x <= 0x39))
			Ok(b.fold(0, |acc, x| acc * 10 + (x - 0x30).to_u64()))
		else
			Err(NotDigits)

	clean = |fields| {
		get = |id|
			fields
				.keep_if(|f| f.id == id)
				.map(|f| f.value.trim())
				.find_first(|v| v != "")
				.map_ok(|v| Known(v)) ?? Missing
		{
			title: get("ETT"),
			artist: get("EAR"),
			album: get("EAL"),
			album_artist: Missing,
			track: Missing,
			disc: Missing,
			date: Missing,
			genres: [],
			comment: Missing,
			bpm: Missing,
			key: Missing,
			compilation: Missing,
			rating: Missing,
			composer: Missing,
			grouping: Missing,
			pictures: 0,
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
		and t.clean.album == Known("Sample Album")
		and t.clean.artist == Known("Sample Artist")
		and t.clean.title == Known("Sample Title")
		and t.clean.lyrics
}

expect {
	t = Lyrics3.read("LYRICSBEGINla laLYRICSEND".to_utf8())
	t.kind == Lyrics3(V1) and t.frames.map(|f| f.size) == [5] and t.clean.lyrics
}

# A field with a bad size ends the fields with a warning.
expect {
	t = Lyrics3.read("LYRICSBEGINETT00002hiLYRxxxxx000029LYRICS200".to_utf8())
	t.clean.title == Known("hi") and t.frames.len() == 1 and t.warnings != []
}

expect Lyrics3.read("LYRICSBEGIN".to_utf8()).frames.len() == 0
expect Lyrics3.read("LYRICSBEGINLYR99999x".to_utf8()).frames.len() == 1
