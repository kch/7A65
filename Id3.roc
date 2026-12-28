## Reads one ID3 tag region into a typed tag, and writes it out as JSON.
##
## A region is the bytes of a single tag, as the host found it in the file:
## an ID3v2 tag from its "ID3" header (footer included), the 128 bytes of an
## ID3v1 tag, or the 227 bytes of an Enhanced TAG. Nothing here trusts a size
## field: every read is bounds-checked, a bad frame becomes an error on that
## frame, and parsing goes on with the next one.

import Ape
import Flac
import JsonOut
import Lyrics3
import Model
import Names

Id3 :: [].{

	## The JSON for one tag region.
	parse : List(U8) -> Str
	parse = |bytes| Id3.to_json(Id3.read(bytes))

	## The image bytes of the region's front cover, or of its first picture
	## when none is marked front cover; empty when it holds no picture.
	cover : List(U8) -> List(U8)
	cover = |bytes| {
		var $front = []
		var $first = []
		for f in Id3.read(bytes).frames {
			match f.body {
				Picture(p) => {
					if p.kind == 3 and $front.is_empty() {
						$front = p.data
					} else {}
					if $first.is_empty() {
						$first = p.data
					} else {}
				}
				_ => {}
			}
		}
		if ($front.is_empty()) $first else $front
	}

	## The typed tag for one tag region.
	read : List(U8) -> Model.Tag
	read = |bytes| match bytes {
		[0x49, 0x44, 0x33, ..] => Id3.read_v2(bytes)
		[0x54, 0x41, 0x47, 0x2B, ..] => Id3.read_enhanced(bytes)
		[0x54, 0x41, 0x47, ..] => Id3.read_v1(bytes)
		[0x41, 0x50, 0x45, 0x54, 0x41, 0x47, 0x45, 0x58, ..] => Ape.read(bytes)
		[0x4C, 0x59, 0x52, 0x49, 0x43, 0x53, 0x42, 0x45, 0x47, 0x49, 0x4E, ..] => Lyrics3.read(bytes)
		[0x66, 0x4C, 0x61, 0x43, ..] => Flac.read(bytes)
		_ => {
			kind: Unknown,
			size: bytes.len(),
			flags: [],
			warnings: ["region does not start with an ID3 or TAG header"],
			frames: [],
			clean: Id3.empty_clean,
		}
	}

	# ID3v2

	read_v2 : List(U8) -> Model.Tag
	read_v2 = |raw| {
		major = Id3.byte(raw, 3)
		revision = Id3.byte(raw, 4)
		f = Id3.byte(raw, 5)
		declared = Id3.syncsafe(raw, 6)
		available = Id3.sat_sub(raw.len(), 10)
		stored = raw.sublist({ start: 10, len: U64.min(declared, available) })
		var $warnings = []
		if declared > available {
			$warnings = $warnings.append("tag says ${declared.to_str()} bytes, region holds ${available.to_str()}")
		} else {
			{}
		}
		flags = Id3.v2_tag_flags(major, f)
		tag_unsync = Id3.flag_set(f, 0x80)
		if major < 2 or major > 4 {
			{
				kind: Id3v2({ major, revision }),
				size: raw.len(),
				flags,
				warnings: $warnings.append("unsupported ID3v2 version, frames not read"),
				frames: [],
				clean: Id3.empty_clean,
			}
		} else if major == 2 and Id3.flag_set(f, 0x40) {
			{
				kind: Id3v2({ major, revision }),
				size: raw.len(),
				flags,
				warnings: $warnings.append("compressed ID3v2.2 tag, frames not read"),
				frames: [],
				clean: Id3.empty_clean,
			}
		} else {
			# ID3v2.2 and 2.3 unsynchronise the whole tag; ID3v2.4 does it per frame.
			body = if (tag_unsync and major < 4) Id3.resync(stored) else stored
			start =
				if (major == 3 and Id3.flag_set(f, 0x40))
					4 + Id3.be32(body, 0)
				else if (major == 4 and Id3.flag_set(f, 0x40))
					Id3.syncsafe(body, 0)
				else
					0
			walked = Id3.read_frames(body, start, major, tag_unsync)
			frames = walked.frames
			{
				kind: Id3v2({ major, revision }),
				size: raw.len(),
				flags,
				warnings: $warnings.concat(walked.warnings),
				frames,
				clean: Id3.clean_v2(frames),
			}
		}
	}

	v2_tag_flags : U8, U8 -> List(Str)
	v2_tag_flags = |major, f| {
		var $out = []
		if Id3.flag_set(f, 0x80) {
			$out = $out.append("unsynchronized")
		} else {}
		if major == 2 and Id3.flag_set(f, 0x40) {
			$out = $out.append("compressed")
		} else {}
		if major >= 3 and Id3.flag_set(f, 0x40) {
			$out = $out.append("extended-header")
		} else {}
		if major >= 3 and Id3.flag_set(f, 0x20) {
			$out = $out.append("experimental")
		} else {}
		if major == 4 and Id3.flag_set(f, 0x10) {
			$out = $out.append("footer")
		} else {}
		$out
	}

	read_frames : List(U8), U64, U8, Bool -> { frames : List(Model.Frame), warnings : List(Str) }
	read_frames = |body, start, major, tag_unsync| {
		n = body.len()
		header = if (major == 2) 6 else 10
		id_len = if (major == 2) 3 else 4
		var $pos = start
		var $frames = []
		var $warnings = []
		var $done = False
		while !$done and $pos + header <= n {
			if Id3.byte(body, $pos) == 0 {
				$done = True
			} else if Id3.byte(body, $pos) == 0xFF and Id3.byte(body, $pos + 1) >= 0xE0 {
				# MPEG frame sync: the audio starts here, inside the tag's declared size.
				$warnings = $warnings.append("audio starts at byte ${$pos.to_str()}, inside the tag's declared size")
				$done = True
			} else if !Id3.valid_id(body.sublist({ start: $pos, len: id_len })) and !Id3.lands_on_frame(body, $pos, major) {
				$warnings = $warnings.append("unreadable frame ID at byte ${$pos.to_str()}, rest of tag skipped")
				$done = True
			} else {
				id = Id3.latin1(body.sublist({ start: $pos, len: id_len }))
				odd_id = !Id3.valid_id(body.sublist({ start: $pos, len: id_len }))
				size = Id3.frame_size(body, $pos, major)
				f1 = if (major == 2) 0 else Id3.byte(body, $pos + 8)
				f2 = if (major == 2) 0 else Id3.byte(body, $pos + 9)
				data_start = $pos + header
				room = Id3.sat_sub(n, data_start)
				data = body.sublist({ start: data_start, len: U64.min(size, room) })
				parsed = Id3.read_frame(major, id, size, f1, f2, data, tag_unsync)
				frame = if (odd_id) { ..parsed, warnings: parsed.warnings.append("unreadable frame ID, kept because its size lands on the next frame") } else parsed
				$frames = $frames.append(
					if (size > room)
						{ ..frame, warnings: frame.warnings.append("frame says ${size.to_str()} bytes, ${room.to_str()} left in tag") }
					else
						frame,
				)
				$pos = data_start + size
			}
		}
		{ frames: $frames, warnings: $warnings }
	}

	## The declared size of the frame at `pos`, by version.
	frame_size : List(U8), U64, U8 -> U64
	frame_size = |body, pos, major|
		if (major == 2)
			Id3.be24(body, pos + 3)
		else if (major == 3)
			Id3.be32(body, pos + 4)
		else
			Id3.v24_frame_size(body, pos)

	## True when the frame at `pos`, read by its declared size, ends exactly
	## at the tag's end, at padding, or at a frame with a valid ID: a frame
	## whose ID is junk but whose size fits like that can be stepped over.
	lands_on_frame : List(U8), U64, U8 -> Bool
	lands_on_frame = |body, pos, major| {
		header = if (major == 2) 6 else 10
		id_len = if (major == 2) 3 else 4
		next = pos + header + Id3.frame_size(body, pos, major)
		if next == body.len() {
			True
		} else if next + id_len > body.len() {
			False
		} else {
			Id3.byte(body, next) == 0 or Id3.valid_id(body.sublist({ start: next, len: id_len }))
		}
	}

	## Frame sizes in ID3v2.4 are syncsafe, but some writers stored plain
	## 32-bit sizes. Take the plain size when a size byte has its top bit set,
	## or when only the plain size lands on the next frame.
	v24_frame_size : List(U8), U64 -> U64
	v24_frame_size = |body, pos| {
		safe = Id3.syncsafe(body, pos + 4)
		plain = Id3.be32(body, pos + 4)
		top_bit = [4, 5, 6, 7].any(|k| Id3.byte(body, pos + k) >= 0x80)
		if (safe == plain)
			safe
		else if (top_bit)
			plain
		else if (Id3.frame_or_end_at(body, pos + 10 + safe))
			safe
		else if (Id3.frame_or_end_at(body, pos + 10 + plain))
			plain
		else
			safe
	}

	frame_or_end_at : List(U8), U64 -> Bool
	frame_or_end_at = |body, p| {
		n = body.len()
		if (p == n)
			True
		else if (p > n)
			False
		else if (Id3.byte(body, p) == 0)
			True
		else
			p + 4 <= n and Id3.valid_id(body.sublist({ start: p, len: 4 }))
	}

	read_frame : U8, Str, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_frame = |major, id, size, f1, f2, data, tag_unsync| {
		if major == 2 {
			{ id, size, flags: [], warnings: [], body: Id3.read_body(major, id, data) }
		} else if major == 3 {
			compressed = Id3.flag_set(f2, 0x80)
			encrypted = Id3.flag_set(f2, 0x40)
			grouped = Id3.flag_set(f2, 0x20)
			var $flags = []
			if Id3.flag_set(f1, 0x80) {
				$flags = $flags.append("discard-on-tag-change")
			} else {}
			if Id3.flag_set(f1, 0x40) {
				$flags = $flags.append("discard-on-file-change")
			} else {}
			if Id3.flag_set(f1, 0x20) {
				$flags = $flags.append("read-only")
			} else {}
			if compressed {
				$flags = $flags.append("compressed")
			} else {}
			if encrypted {
				$flags = $flags.append("encrypted")
			} else {}
			if grouped {
				$flags = $flags.append("grouped")
			} else {}
			skip = (if (compressed) 4 else 0) + (if (encrypted) 1 else 0) + (if (grouped) 1 else 0)
			payload = data.drop_first(skip)
			body =
				if (encrypted)
					Encrypted
				else if (compressed)
					Compressed
				else
					Id3.read_body(major, id, payload)
			{ id, size, flags: $flags, warnings: [], body }
		} else {
			grouped = Id3.flag_set(f2, 0x40)
			compressed = Id3.flag_set(f2, 0x08)
			encrypted = Id3.flag_set(f2, 0x04)
			unsync = Id3.flag_set(f2, 0x02)
			length_given = Id3.flag_set(f2, 0x01)
			var $flags = []
			if Id3.flag_set(f1, 0x40) {
				$flags = $flags.append("discard-on-tag-change")
			} else {}
			if Id3.flag_set(f1, 0x20) {
				$flags = $flags.append("discard-on-file-change")
			} else {}
			if Id3.flag_set(f1, 0x10) {
				$flags = $flags.append("read-only")
			} else {}
			if grouped {
				$flags = $flags.append("grouped")
			} else {}
			if compressed {
				$flags = $flags.append("compressed")
			} else {}
			if encrypted {
				$flags = $flags.append("encrypted")
			} else {}
			if unsync {
				$flags = $flags.append("unsynchronized")
			} else {}
			if length_given {
				$flags = $flags.append("data-length")
			} else {}
			skip = (if (grouped) 1 else 0) + (if (encrypted) 1 else 0) + (if (length_given) 4 else 0)
			stored = data.drop_first(skip)
			payload = if (unsync or tag_unsync) Id3.resync(stored) else stored
			body =
				if (encrypted)
					Encrypted
				else if (compressed)
					Compressed
				else
					Id3.read_body(major, id, payload)
			{ id, size, flags: $flags, warnings: [], body }
		}
	}

	## The body of one frame, by what the frame ID says it holds.
	read_body : U8, Str, List(U8) -> Model.Body
	read_body = |major, raw_id, d| {
		id = if (major == 2) Names.v23_id(raw_id) else raw_id
		enc = Id3.byte(d, 0)
		if raw_id == "PIC" {
			# ID3v2.2 pictures name the format in 3 bytes instead of a MIME type.
			format = Id3.latin1(d.sublist({ start: 1, len: 3 }))
			desc = Id3.take_term(d, 5, enc)
			Picture({ mime: format, kind: Id3.byte(d, 4), desc: Id3.decode(desc.value, enc), size: Id3.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next) })
		} else if id == "TXXX" {
			desc = Id3.take_term(d, 1, enc)
			UserText({ desc: Id3.decode(desc.value, enc), values: Id3.text_values(d.drop_first(desc.next), enc) })
		} else if id.starts_with("T") {
			Text(Id3.text_values(d.drop_first(1), enc))
		} else if id == "COMM" or id == "USLT" {
			lang = Id3.latin1(d.sublist({ start: 1, len: 3 }))
			desc = Id3.take_term(d, 4, enc)
			text = Id3.take_term(d, desc.next, enc)
			note = { lang, desc: Id3.decode(desc.value, enc), text: Id3.decode(text.value, enc) }
			if (id == "COMM") Comment(note) else Lyrics(note)
		} else if id == "APIC" {
			mime = Id3.take_term(d, 1, 0)
			desc = Id3.take_term(d, mime.next + 1, enc)
			Picture({ mime: Id3.latin1(mime.value), kind: Id3.byte(d, mime.next), desc: Id3.decode(desc.value, enc), size: Id3.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next) })
		} else if id == "WXXX" {
			desc = Id3.take_term(d, 1, enc)
			url = Id3.take_term(d, desc.next, 0)
			UserUrl({ desc: Id3.decode(desc.value, enc), url: Id3.latin1(url.value) })
		} else if id.starts_with("W") {
			Url(Id3.latin1(Id3.take_term(d, 0, 0).value))
		} else if id == "POPM" {
			email = Id3.take_term(d, 0, 0)
			counter = d.drop_first(email.next + 1)
			Popularimeter({ email: Id3.latin1(email.value), rating: Id3.byte(d, email.next), count: counter.fold(0, |acc, b| acc * 256 + b.to_u64()) })
		} else if id == "UFID" or id == "PRIV" {
			owner = Id3.take_term(d, 0, 0)
			rest = d.drop_first(owner.next)
			Owned({ owner: Id3.latin1(owner.value), size: rest.len(), preview: Id3.peek(rest) })
		} else if id == "GEOB" {
			mime = Id3.take_term(d, 1, 0)
			file = Id3.take_term(d, mime.next, enc)
			desc = Id3.take_term(d, file.next, enc)
			Object({ mime: Id3.latin1(mime.value), file: Id3.decode(file.value, enc), desc: Id3.decode(desc.value, enc), size: Id3.sat_sub(d.len(), desc.next) })
		} else {
			Unknown({ preview: Id3.peek(d) })
		}
	}

	# ID3v1 and Enhanced TAG

	read_v1 : List(U8) -> Model.Tag
	read_v1 = |b| {
		v11 = b.len() >= 128 and Id3.byte(b, 125) == 0 and Id3.byte(b, 126) != 0
		title = Id3.v1_text(b, 3, 30)
		artist = Id3.v1_text(b, 33, 30)
		album = Id3.v1_text(b, 63, 30)
		year = Id3.v1_text(b, 93, 4)
		comment = Id3.v1_text(b, 97, if (v11) 28 else 30)
		track = Id3.byte(b, 126).to_u64()
		genre_number = Id3.byte(b, 127).to_u64()
		genre = if (genre_number == 255) "" else Names.genre(genre_number) ?? "Unknown (${genre_number.to_str()})"
		field = |id, value| { id, size: 0, flags: [], warnings: [], body: Field(value) }
		frames =
			[field("title", title), field("artist", artist), field("album", album), field("year", year), field("comment", comment)]
				.concat(if (v11) [field("track", track.to_str())] else [])
				.append(field("genre", if (genre_number == 255) "" else "${genre_number.to_str()} ${genre}"))
		var $warnings = []
		if b.len() < 128 {
			$warnings = $warnings.append("ID3v1 tag is ${b.len().to_str()} bytes, not 128")
		} else {}
		{
			kind: Id3v1({ track: v11 }),
			size: b.len(),
			flags: [],
			warnings: $warnings,
			frames,
			clean: {
				..Id3.empty_clean,
				title: Id3.known_text(title),
				artist: Id3.known_text(artist),
				album: Id3.known_text(album),
				date: Id3.known_text(year),
				comment: Id3.known_text(comment),
				track: { number: if (v11) Known(track) else Missing, total: Missing },
				genres: if (genre == "") [] else [genre],
			},
		}
	}

	## Enhanced TAG holds the next 60 bytes of title, artist and album after the
	## ID3v1 tag's 30, plus a free-text genre, a speed and start and end times.
	read_enhanced : List(U8) -> Model.Tag
	read_enhanced = |b| {
		title = Id3.v1_text(b, 4, 60)
		artist = Id3.v1_text(b, 64, 60)
		album = Id3.v1_text(b, 124, 60)
		speed = match Id3.byte(b, 184) {
			1 => "slow"
			2 => "medium"
			3 => "fast"
			4 => "hardcore"
			_ => ""
		}
		genre = Id3.v1_text(b, 185, 30)
		start = Id3.v1_text(b, 215, 6)
		end = Id3.v1_text(b, 221, 6)
		field = |id, value| { id, size: 0, flags: [], warnings: [], body: Field(value) }
		{
			kind: EnhancedTag,
			size: b.len(),
			flags: [],
			warnings: if (b.len() < 227) ["Enhanced TAG is ${b.len().to_str()} bytes, not 227"] else [],
			frames: [
				field("title", title),
				field("artist", artist),
				field("album", album),
				field("speed", speed),
				field("genre", genre),
				field("start", start),
				field("end", end),
			],
			clean: {
				..Id3.empty_clean,
				title: Id3.known_text(title),
				artist: Id3.known_text(artist),
				album: Id3.known_text(album),
				genres: if (genre == "") [] else [genre],
			},
		}
	}

	## Latin-1 text from a fixed field, cut at the first NUL, trailing spaces dropped.
	v1_text : List(U8), U64, U64 -> Str
	v1_text = |b, start, len| {
		field = b.sublist({ start, len })
		Id3.latin1(field.keep_until(|x| x == 0)).trim_end()
	}

	# The clean record

	empty_clean : Model.Clean
	empty_clean = {
		title: Missing,
		artist: Missing,
		album: Missing,
		album_artist: Missing,
		track: { number: Missing, total: Missing },
		disc: { number: Missing, total: Missing },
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
		lyrics: False,
	}

	clean_v2 : List(Model.Frame) -> Model.Clean
	clean_v2 = |frames| {
		text = |ids| Id3.first_text(frames, ids)
		track = Id3.position(text(["TRCK", "TRK"]))
		disc = Id3.position(text(["TPOS", "TPA"]))
		date = Id3.date_of(frames)
		rating = Id3.first_rating(frames)
		{
			title: text(["TIT2", "TT2"]),
			artist: text(["TPE1", "TP1"]),
			album: text(["TALB", "TAL"]),
			album_artist: text(["TPE2", "TP2"]),
			track,
			disc,
			date,
			genres: Id3.genres_of(frames),
			comment: Id3.comment_of(frames),
			bpm: text(["TBPM", "TBP"]),
			key: text(["TKEY", "TKE"]),
			compilation: match text(["TCMP", "TCP"]) {
				Known(v) => if (v == "1") Known(True) else if (v == "0") Known(False) else Missing
				Missing => Missing
			},
			rating: match rating {
				Known(r) => Known(Popm(r))
				Missing => Missing
			},
			composer: text(["TCOM", "TCM"]),
			grouping: text(["TIT1", "TT1"]),
			pictures: frames.keep_if(|f| match f.body {
				Picture(_) => True
				_ => False
			}).len(),
			lyrics: frames.any(|f| match f.body {
				Lyrics(n) => n.text.trim() != ""
				_ => False
			}),
		}
	}

	## The values of the first text frame among `ids` that has text, joined.
	first_text : List(Model.Frame), List(Str) -> Model.Opt(Str)
	first_text = |frames, ids| {
		var $found = Missing
		for f in frames {
			if $found == Missing and ids.contains(f.id) {
				match f.body {
					Text(values) => {
						joined = Str.join_with(values.map(Str.trim).keep_if(|v| v != ""), "; ")
						if joined != "" {
							$found = Known(joined)
						} else {}
					}
					_ => {}
				}
			} else {
				{}
			}
		}
		$found
	}

	## "3/12" as track 3 of 12. Either half may be missing.
	position : Model.Opt(Str) -> { number : Model.Opt(U64), total : Model.Opt(U64) }
	position = |text| match text {
		Missing => { number: Missing, total: Missing }
		Known(s) => {
			(a, b) = match s.split_first("/") {
				Ok({ before, after }) => (before, after)
				Err(_) => (s, "")
			}
			{ number: Id3.known_num(a), total: Id3.known_num(b) }
		}
	}

	## TDRC in ID3v2.4; TYER with TDAT (DDMM) in ID3v2.3 and 2.2.
	date_of : List(Model.Frame) -> Model.Opt(Str)
	date_of = |frames| match Id3.first_text(frames, ["TDRC"]) {
		Known(d) => Known(d)
		Missing => match Id3.first_text(frames, ["TYER", "TYE"]) {
			Missing => Missing
			Known(year) => match Id3.first_text(frames, ["TDAT", "TDA"]) {
				Known(ddmm) if ddmm.count_utf8_bytes() == 4 and year.count_utf8_bytes() == 4 => {
					digits = ddmm.to_utf8()
					day = Str.from_utf8_lossy(digits.take_first(2))
					month = Str.from_utf8_lossy(digits.drop_first(2))
					Known("${year}-${month}-${day}")
				}
				_ => Known(year)
			}
		}
	}

	year_of : Str -> Model.Opt(U64)
	year_of = |date| {
		head = date.to_utf8().take_first(4)
		if (head.len() == 4) Id3.known_num(Str.from_utf8_lossy(head)) else Missing
	}

	## Genre names from TCON. "(13)" and "13" are ID3v1 genre numbers, "(RX)"
	## and "(CR)" are Remix and Cover, "((" starts literal text, and text after
	## the references refines them, so "(4)Eurodisco" gives both names.
	genres_of : List(Model.Frame) -> List(Str)
	genres_of = |frames| {
		var $values = []
		for f in frames {
			if $values.is_empty() and (f.id == "TCON" or f.id == "TCO") {
				match f.body {
					Text(vs) => {
						$values = vs
					}
					_ => {}
				}
			} else {
				{}
			}
		}
		var $out = []
		for v in $values {
			for name in Id3.genre_names(v.trim()) {
				if name != "" and !$out.contains(name) {
					$out = $out.append(name)
				} else {}
			}
		}
		$out
	}

	genre_names : Str -> List(Str)
	genre_names = |v| {
		var $rest = v
		var $out = []
		var $done = False
		while !$done and $rest.starts_with("(") and !$rest.starts_with("((") {
			match $rest.drop_prefix("(").split_first(")") {
				Ok({ before, after }) => {
					$out = $out.append(Id3.genre_ref(before))
					$rest = after
				}
				Err(_) => {
					$done = True
				}
			}
		}
		text = if ($rest.starts_with("((")) $rest.drop_prefix("(") else $rest
		if (text == "")
			$out
		else if ($out.is_empty())
			[Id3.genre_ref(text)]
		else
			$out.append(text)
	}

	genre_ref : Str -> Str
	genre_ref = |s| {
		if (s == "RX")
			"Remix"
		else if (s == "CR")
			"Cover"
		else
			match U64.from_str(s) {
				Ok(n) => Names.genre(n) ?? s
				Err(_) => s
			}
	}

	## The comment with no description, or else the first one that isn't an
	## iTunes data comment such as iTunNORM or iTunSMPB.
	comment_of : List(Model.Frame) -> Model.Opt(Str)
	comment_of = |frames| {
		var $plain = Missing
		var $other = Missing
		for f in frames {
			match f.body {
				Comment({ desc, text, .. }) =>
					if text.trim() == "" {
						{}
					} else if desc == "" and $plain == Missing {
						$plain = Known(text.trim())
					} else if !desc.starts_with("iTun") and $other == Missing {
						$other = Known(text.trim())
					} else {
						{}
					}
				_ => {}
			}
		}
		if ($plain != Missing) $plain else $other
	}

	first_rating : List(Model.Frame) -> Model.Opt(U8)
	first_rating = |frames| {
		var $found = Missing
		for f in frames {
			match f.body {
				Popularimeter({ rating, .. }) => if $found == Missing {
					$found = Known(rating)
				} else {}
				_ => {}
			}
		}
		$found
	}

	## Stars from a rating on any scale. A percentage rounds to the nearest
	## fifth; a star count past 5 gives none.
	rating_stars : Model.Rating -> Model.Opt(U8)
	rating_stars = |r| match r {
		Popm(p) => Known(Id3.stars(p))
		Stars(n) => if (n <= 5) Known(n) else Missing
		Percent(p) => if (p <= 100) Known((p + 10) // 20) else Missing
	}

	## Stars from a POPM rating, on the scale Windows Media Player writes:
	## 1, 64, 128, 196 and 255 for one to five stars.
	stars : U8 -> U8
	stars = |r| {
		if (r == 0)
			0
		else if (r < 64)
			1
		else if (r < 128)
			2
		else if (r < 196)
			3
		else if (r < 255)
			4
		else
			5
	}

	known_text : Str -> Model.Opt(Str)
	known_text = |s| if (s.trim() == "") Missing else Known(s.trim())

	known_num : Str -> Model.Opt(U64)
	known_num = |s| match U64.from_str(s.trim()) {
		Ok(n) => Known(n)
		Err(_) => Missing
	}

	# Text

	## The values of a text frame: one per terminator-separated string, with
	## an empty trailing value from a final terminator dropped.
	text_values : List(U8), U8 -> List(Str)
	text_values = |d, enc| {
		var $out = []
		var $pos = 0
		while $pos < d.len() {
			t = Id3.take_term(d, $pos, enc)
			$out = $out.append(Id3.decode(t.value, enc))
			$pos = t.next
		}
		$out
	}

	## The string starting at `start`, up to its terminator (one NUL, or two
	## aligned NULs for UTF-16), and where the next string starts.
	take_term : List(U8), U64, U8 -> { value : List(U8), next : U64 }
	take_term = |d, start, enc| {
		n = d.len()
		wide = enc == 1 or enc == 2
		if start >= n {
			{ value: [], next: n }
		} else {
			var $i = start
			var $end = n
			while $end == n and (if (wide) $i + 1 < n else $i < n) {
				if wide {
					if Id3.byte(d, $i) == 0 and Id3.byte(d, $i + 1) == 0 {
						$end = $i
					} else {
						$i = $i + 2
					}
				} else {
					if Id3.byte(d, $i) == 0 {
						$end = $i
					} else {
						$i = $i + 1
					}
				}
			}
			next = if ($end == n) n else U64.min(n, $end + (if (wide) 2 else 1))
			{ value: d.sublist({ start, len: $end - start }), next }
		}
	}

	## Text in one of the four ID3v2 encodings: 0 Latin-1, 1 UTF-16 with a
	## byte order mark, 2 UTF-16BE, 3 UTF-8. UTF-16 without a mark reads as
	## little-endian, as most writers that leave it out mean.
	decode : List(U8), U8 -> Str
	decode = |b, enc| {
		if (enc == 0)
			Id3.latin1(b)
		else if (enc == 1)
			match Str.from_utf16_bom_lossy(b) {
				Ok(s) => s
				Err(_) => Str.from_utf16_le_lossy(b)
			}
		else if (enc == 2)
			Str.from_utf16_be_lossy(b)
		else
			Str.from_utf8_lossy(b)
	}

	## Latin-1 bytes are the first 256 code points, so each byte above 0x7F
	## becomes two UTF-8 bytes.
	latin1 : List(U8) -> Str
	latin1 = |b| {
		var $out = List.with_capacity(b.len())
		for x in b {
			if x < 0x80 {
				$out = $out.append(x)
			} else {
				$out = $out.append(U8.bitwise_or(0xC0, U8.shr_zf_wrap(x, 6))).append(U8.bitwise_or(0x80, U8.bitwise_and(x, 0x3F)))
			}
		}
		Str.from_utf8_lossy($out)
	}

	## Printable ASCII as text, anything else as the first 16 bytes in hex.
	peek : List(U8) -> Str
	peek = |d| {
		head = d.take_first(32)
		if !d.is_empty() and head.all(|x| x >= 0x20 and x < 0x7F) {
			text = Str.from_utf8_lossy(head)
			if (d.len() > 32) "${text}..." else text
		} else {
			hex = Str.join_with(d.take_first(16).map(JsonOut.hex_byte), " ")
			if (d.len() > 16) "${hex} ..." else hex
		}
	}

	# Bytes

	byte : List(U8), U64 -> U8
	byte = |b, i| b.get(i) ?? 0

	be24 : List(U8), U64 -> U64
	be24 = |b, i| [0, 1, 2].fold(0, |acc, k| acc * 256 + Id3.byte(b, i + k).to_u64())

	be32 : List(U8), U64 -> U64
	be32 = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 256 + Id3.byte(b, i + k).to_u64())

	## Four bytes of seven bits each, top bits ignored.
	syncsafe : List(U8), U64 -> U64
	syncsafe = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 128 + U8.bitwise_and(Id3.byte(b, i + k), 0x7F).to_u64())

	## Undoes unsynchronization: every 0xFF 0x00 pair loses its 0x00.
	resync : List(U8) -> List(U8)
	resync = |b| {
		var $out = List.with_capacity(b.len())
		var $after_ff = False
		for x in b {
			if $after_ff and x == 0 {
				$after_ff = False
			} else {
				$out = $out.append(x)
				$after_ff = x == 0xFF
			}
		}
		$out
	}

	## Frame IDs are capital letters and digits.
	valid_id : List(U8) -> Bool
	valid_id = |id| !id.is_empty() and id.all(|x| (x >= 0x41 and x <= 0x5A) or (x >= 0x30 and x <= 0x39))

	flag_set : U8, U8 -> Bool
	flag_set = |flags, bit| U8.bitwise_and(flags, bit) != 0

	sat_sub : U64, U64 -> U64
	sat_sub = |a, b| if (a > b) a - b else 0

	# JSON

	to_json : Model.Tag -> Str
	to_json = |t| JsonOut.obj([
		("kind", JsonOut.str(Id3.kind_name(t.kind))),
		("version", JsonOut.str(Id3.kind_version(t.kind))),
		("size", JsonOut.num(t.size)),
		("flags", JsonOut.strs(t.flags)),
		("warnings", JsonOut.strs(t.warnings)),
		("clean", Id3.clean_json(t.clean)),
		("frames", JsonOut.arr(t.frames.map(Id3.frame_json))),
	])

	## The kind of tag, as the JSON names it.
	kind_name : Model.Kind -> Str
	kind_name = |k| match k {
		Id3v2(_) => "id3v2"
		Id3v1(_) => "id3v1"
		EnhancedTag => "id3v1-enhanced"
		Ape(_) => "ape"
		Lyrics3(_) => "lyrics3"
		Flac => "flac"
		Unknown => "unknown"
	}

	## The version, as the JSON writes it: "2.3.0", "1.1", "TAG+", or empty.
	kind_version : Model.Kind -> Str
	kind_version = |k| match k {
		Id3v2({ major, revision }) => "2.${major.to_str()}.${revision.to_str()}"
		Id3v1({ track }) => if (track) "1.1" else "1.0"
		EnhancedTag => "TAG+"
		Ape({ version }) => version.to_str()
		Lyrics3({ version }) => version.to_str()
		Flac => ""
		Unknown => ""
	}

	## The year a clean record's date starts with.
	clean_year : Model.Clean -> Model.Opt(U64)
	clean_year = |c| match c.date {
		Known(d) => Id3.year_of(d)
		Missing => Missing
	}

	frame_json : Model.Frame -> Str
	frame_json = |f| {
		base = [
			("id", JsonOut.str(f.id)),
			("size", JsonOut.num(f.size)),
			("flags", JsonOut.strs(f.flags)),
			("warnings", JsonOut.strs(f.warnings)),
		]
		JsonOut.obj(base.concat(Id3.body_pairs(f.body)))
	}

	body_pairs : Model.Body -> List((Str, Str))
	body_pairs = |body| match body {
		Text(vs) => [("type", JsonOut.str("text")), ("values", JsonOut.strs(vs))]
		UserText({ desc, values }) => [("type", JsonOut.str("user-text")), ("desc", JsonOut.str(desc)), ("values", JsonOut.strs(values))]
		Comment(n) => [("type", JsonOut.str("comment")), ("lang", JsonOut.str(n.lang)), ("desc", JsonOut.str(n.desc)), ("text", JsonOut.str(n.text))]
		Lyrics(n) => [("type", JsonOut.str("lyrics")), ("lang", JsonOut.str(n.lang)), ("desc", JsonOut.str(n.desc)), ("text", JsonOut.str(n.text))]
		Picture(p) => [
			("type", JsonOut.str("picture")),
			("mime", JsonOut.str(p.mime)),
			("picture_type", JsonOut.num(p.kind.to_u64())),
			("picture_name", JsonOut.str(Names.picture(p.kind))),
			("desc", JsonOut.str(p.desc)),
			("data_size", JsonOut.num(p.size)),
		]
		Url(u) => [("type", JsonOut.str("url")), ("url", JsonOut.str(u))]
		UserUrl({ desc, url }) => [("type", JsonOut.str("user-url")), ("desc", JsonOut.str(desc)), ("url", JsonOut.str(url))]
		Popularimeter(p) => [("type", JsonOut.str("popularimeter")), ("email", JsonOut.str(p.email)), ("rating", JsonOut.num(p.rating.to_u64())), ("count", JsonOut.num(p.count))]
		Owned(o) => [("type", JsonOut.str("owned")), ("owner", JsonOut.str(o.owner)), ("data_size", JsonOut.num(o.size)), ("preview", JsonOut.str(o.preview))]
		Object(o) => [("type", JsonOut.str("object")), ("mime", JsonOut.str(o.mime)), ("file", JsonOut.str(o.file)), ("desc", JsonOut.str(o.desc)), ("data_size", JsonOut.num(o.size))]
		Field(v) => [("type", JsonOut.str("field")), ("values", JsonOut.strs([v]))]
		Compressed => [("type", JsonOut.str("compressed"))]
		Encrypted => [("type", JsonOut.str("encrypted"))]
		Unknown({ preview }) => [("type", JsonOut.str("unknown")), ("preview", JsonOut.str(preview))]
	}

	clean_json : Model.Clean -> Str
	clean_json = |c| {
		s = |key, o| match o {
			Known(v) => [(key, JsonOut.str(v))]
			Missing => []
		}
		n = |key, o| match o {
			Known(v) => [(key, JsonOut.num(v))]
			Missing => []
		}
		pairs = s("title", c.title)
			.concat(s("artist", c.artist))
			.concat(s("album", c.album))
			.concat(s("album_artist", c.album_artist))
			.concat(n("track", c.track.number))
			.concat(n("track_total", c.track.total))
			.concat(n("disc", c.disc.number))
			.concat(n("disc_total", c.disc.total))
			.concat(s("date", c.date))
			.concat(n("year", Id3.clean_year(c)))
			.concat(if (c.genres.is_empty()) [] else [("genres", JsonOut.strs(c.genres))])
			.concat(s("comment", c.comment))
			.concat(s("bpm", c.bpm))
			.concat(s("key", c.key))
			.concat(
				match c.compilation {
					Known(v) => [("compilation", JsonOut.bool(v))]
					Missing => []
				},
			)
			.concat(
				match c.rating {
					Known(Popm(v)) | Known(Stars(v)) | Known(Percent(v)) => [("rating", JsonOut.num(v.to_u64()))]
					Missing => []
				},
			)
			.concat(
				match c.rating {
					Known(r) => match Id3.rating_stars(r) {
						Known(count) => [("stars", JsonOut.num(count.to_u64()))]
						Missing => []
					}
					Missing => []
				},
			)
			.concat(s("composer", c.composer))
			.concat(s("grouping", c.grouping))
			.concat(if (c.pictures == 0) [] else [("pictures", JsonOut.num(c.pictures))])
			.concat(if (c.lyrics) [("lyrics", JsonOut.bool(True))] else [])
		JsonOut.obj(pairs)
	}
}


# Tests. Fixtures are built here from synthetic text.

expect Id3.resync([0xFF, 0x00, 0xE0, 0x01, 0xFF, 0x00, 0x00]) == [0xFF, 0xE0, 0x01, 0xFF, 0x00]
expect Id3.syncsafe([0x00, 0x00, 0x02, 0x01], 0) == 257
expect Id3.latin1([0x63, 0x61, 0x66, 0xE9]) == "caf\u(e9)"
expect Id3.take_term([0x61, 0x00, 0x62], 0, 0) == { value: [0x61], next: 2 }
expect Id3.take_term([0x61, 0x00, 0x00, 0x62, 0x00, 0x00], 0, 2) == { value: [0x61, 0x00, 0x00, 0x62], next: 6 }
expect Id3.take_term([0x61], 5, 0) == { value: [], next: 1 }
expect Id3.text_values([0x61, 0x00, 0x62, 0x00], 3) == ["a", "b"]
expect Id3.genre_names("(17)") == ["Rock"]
expect Id3.genre_names("(4)Eurodisco") == ["Disco", "Eurodisco"]
expect Id3.genre_names("13") == ["Pop"]
expect Id3.genre_names("((Weird)") == ["(Weird)"]
expect Id3.genre_names("(RX)(CR)") == ["Remix", "Cover"]
expect Id3.genre_names("Shoegaze") == ["Shoegaze"]
expect Id3.stars(196) == 4
expect Id3.peek([0x01, 0x02]) == "01 02"
expect Id3.peek("abc".to_utf8()) == "abc"

# ID3v2.3: Latin-1, UTF-16 with BOM, n/total, (17), COMM, TYER + TDAT, POPM, APIC.
expect {
	be32 = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())
	frame = |id, body| id.to_utf8().concat(be32(body.len())).concat([0, 0]).concat(body)
	frames =
		frame("TIT2", [0].concat("Sample Title".to_utf8()))
			.concat(frame("TPE1", [1, 0xFF, 0xFE, 0x54, 0x00, 0xE9, 0x00]))
			.concat(frame("TRCK", [0].concat("3/12".to_utf8())))
			.concat(frame("TCON", [0].concat("(17)".to_utf8())))
			.concat(frame("COMM", [0].concat("eng".to_utf8()).concat([0]).concat("a note".to_utf8())))
			.concat(frame("COMM", [0].concat("eng".to_utf8()).concat("iTunNORM".to_utf8()).concat([0]).concat(" 0000".to_utf8())))
			.concat(frame("TYER", [0].concat("1999".to_utf8())))
			.concat(frame("TDAT", [0].concat("2412".to_utf8())))
			.concat(frame("POPM", "x@example.org".to_utf8().concat([0, 196, 0, 7])))
			.concat(frame("APIC", [0].concat("image/png".to_utf8()).concat([0, 3]).concat("front".to_utf8()).concat([0, 1, 2, 3, 4])))
			.concat([0, 0, 0, 0])
	size = frames.len()
	tag = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, (size // 128).to_u8_wrap(), (size % 128).to_u8_wrap()].concat(frames)
	t = Id3.read(tag)
	c = t.clean
	t.kind == Id3v2({ major: 3, revision: 0 })
		and t.warnings == []
		and t.frames.len() == 10
		and c.title == Known("Sample Title")
		and c.artist == Known("T\u(e9)")
		and c.track.number == Known(3)
		and c.track.total == Known(12)
		and c.genres == ["Rock"]
		and c.comment == Known("a note")
		and c.date == Known("1999-12-24")
		and Id3.clean_year(c) == Known(1999)
		and c.rating == Known(Popm(196))
		and c.rating == Known(Popm(196))
		and (t.frames.get(9) ?? { id: "", size: 0, flags: [], warnings: [], body: Encrypted }).body == Picture({ mime: "image/png", kind: 3, desc: "front", size: 4, data: [1, 2, 3, 4] })
		and t.clean.pictures == 1
}

# ID3v2.4: syncsafe frame sizes, UTF-8 multi-values, a per-frame unsynchronized
# frame with a data length indicator, TDRC, TCON by number.
expect {
	ss = |n| [(n // 2097152) % 128, (n // 16384) % 128, (n // 128) % 128, n % 128].map(|x| x.to_u8_wrap())
	frame = |id, f2, body| id.to_utf8().concat(ss(body.len())).concat([0, f2]).concat(body)
	unsynced = [0, 0x61, 0xFF, 0x00, 0xE0]
	frames =
		frame("TPE1", 0, [3].concat("One".to_utf8()).concat([0]).concat("Two".to_utf8()))
			.concat(frame("TDRC", 0, [3].concat("2001-02-03".to_utf8())))
			.concat(frame("TCON", 0, [3].concat("13".to_utf8()).concat([0]).concat("Synth".to_utf8())))
			.concat(frame("TXXX", 0x03, ss(4).concat(unsynced)))
	size = frames.len()
	tag = [0x49, 0x44, 0x33, 4, 0, 0].concat(ss(size)).concat(frames)
	t = Id3.read(tag)
	txxx = (t.frames.get(3) ?? { id: "", size: 0, flags: [], warnings: [], body: Encrypted })
	t.kind == Id3v2({ major: 4, revision: 0 })
		and t.clean.artist == Known("One; Two")
		and t.clean.date == Known("2001-02-03")
		and Id3.clean_year(t.clean) == Known(2001)
		and t.clean.genres == ["Pop", "Synth"]
		and txxx.flags == ["unsynchronized", "data-length"]
		and txxx.body == UserText({ desc: "a\u(ff)\u(e0)", values: [] })
}

# ID3v2.2: 3-character IDs, 24-bit sizes, PIC.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, body.len().to_u8_wrap()]).concat(body)
	frames =
		frame("TT2", [0].concat("Old Title".to_utf8()))
			.concat(frame("TP1", [0].concat("Old Artist".to_utf8())))
			.concat(frame("PIC", [0].concat("JPG".to_utf8()).concat([3, 0, 9, 9])))
	tag = [0x49, 0x44, 0x33, 2, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	t = Id3.read(tag)
	pic = (t.frames.get(2) ?? { id: "", size: 0, flags: [], warnings: [], body: Encrypted })
	t.kind == Id3v2({ major: 2, revision: 0 })
		and t.clean.title == Known("Old Title")
		and t.clean.artist == Known("Old Artist")
		and pic.body == Picture({ mime: "JPG", kind: 3, desc: "", size: 2, data: [9, 9] })
		and Id3.cover(tag) == [9, 9]
}

# ID3v1.1 with a track number and a genre.
expect {
	pad = |s, n| s.to_utf8().concat(List.repeat(0, n - s.count_utf8_bytes()))
	tag = "TAG".to_utf8()
		.concat(pad("Short Title", 30))
		.concat(pad("Someone", 30))
		.concat(pad("Record", 30))
		.concat("1987".to_utf8())
		.concat(pad("hi", 28))
		.concat([0, 7, 17])
	t = Id3.read(tag)
	t.kind == Id3v1({ track: True })
		and t.clean.title == Known("Short Title")
		and t.clean.track.number == Known(7)
		and Id3.clean_year(t.clean) == Known(1987)
		and t.clean.genres == ["Rock"]
}

# Damaged tags: a frame larger than the tag, a bad frame ID, a cut-off header.
expect {
	frames = "TIT2".to_utf8().concat([0, 0, 0, 200, 0, 0, 0]).concat("Cut".to_utf8())
	tag = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	t = Id3.read(tag)
	f = (t.frames.get(0) ?? { id: "", size: 0, flags: [], warnings: [], body: Encrypted })
	f.warnings != [] and t.clean.title == Known("Cut")
}

expect {
	tag = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 12].concat("ti!2".to_utf8()).concat([0, 0, 0, 1, 0, 0, 0, 0])
	t = Id3.read(tag)
	t.frames == [] and t.warnings != []
}

expect Id3.read([0x49, 0x44, 0x33]).frames == []
expect Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0x7F, 0x7F, 0x7F, 0x7F]).warnings != []
expect Id3.read([0x54, 0x41, 0x47]).kind == Id3v1({ track: False })
expect Id3.parse([]).starts_with("{\"kind\":\"unknown\"")

# A frame with a junk ID whose size lands on the next frame is kept, and the
# frames after it are read.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("????", [0].concat("(c) 2001".to_utf8())).concat(frame("TIT2", [0].concat("After".to_utf8())))
	tag = [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	t = Id3.read(tag)
	t.frames.len() == 2 and t.clean.title == Known("After") and t.warnings.is_empty()
}

# Audio inside the declared size ends the frames with a warning that says so.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TIT2", [0].concat("Short".to_utf8())).concat([0xFF, 0xFB, 0x90, 0x00, 0, 0, 0, 0, 0, 0])
	tag = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	t = Id3.read(tag)
	t.clean.title == Known("Short") and t.warnings == ["audio starts at byte 16, inside the tag's declared size"]
}
