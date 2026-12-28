## Reads one ID3 tag region into a typed tag, and writes it out as JSON.
##
## A region is the bytes of a single tag, as the host found it in the file:
## an ID3v2 tag from its "ID3" header (footer included), the 128 bytes of an
## ID3v1 tag, or the 227 bytes of an Enhanced TAG. Nothing here trusts a size
## field: every read is bounds-checked, a bad frame becomes an error on that
## frame, and parsing goes on with the next one.

import Ape
import Bytes
import Flac
import JsonOut
import Lyrics3
import Model
import Mp4
import Names

Id3 :: [].{

	## The JSON for one tag region.
	parse : List(U8) -> Str
	parse = |bytes| Id3.to_json(Id3.read(bytes))

	## The image bytes of the region's front cover, or of its first picture
	## when none is marked front cover; empty when it holds no picture.
	cover : List(U8) -> List(U8)
	cover = |bytes| {
		images = Id3.read(bytes).frames.keep_oks(Id3.picture_of).keep_if(|p| !p.data.is_empty())
		front = images.find_first(|p| p.kind == 3)
		match front {
			Ok(p) => p.data
			Err(_) => images.first().map_ok(|p| p.data) ?? []
		}
	}

	picture_of : Model.Frame -> Try({ mime : Str, kind : U32, desc : Str, size : U64, data : List(U8) }, [NotPicture])
	picture_of = |f| match f.body {
		Picture(p) => Ok(p)
		_ => Err(NotPicture)
	}

	## The typed tag for one tag region.
	read : List(U8) -> Model.Tag
	read = |bytes| {
		# An APE tag without a header starts with its first item; its footer ends the region.
		n = bytes.len()
		if n >= 32 and bytes.sublist({ start: n - 32, len: 8 }) == "APETAGEX".to_utf8() and bytes.sublist({ start: 0, len: 8 }) != "APETAGEX".to_utf8() return Ape.read(bytes)
		Id3.read_magic(bytes)
	}

	## A POPM play counter: a big-endian number of any length, held at the
	## largest U64 when it has more than 8 bytes of value.
	counter : List(U8) -> U64
	counter = |bytes| bytes.fold_until(0, |n, b| if (n > U64.highest // 256) Break(U64.highest) else Continue(n * 256 + b.to_u64()))

	## The typed tag for a region, picked by the magic it starts with.
	read_magic : List(U8) -> Model.Tag
	read_magic = |bytes| match bytes {
		[0x49, 0x44, 0x33, ..] => Id3.read_v2(bytes)
		[0x54, 0x41, 0x47, 0x2B, ..] => Id3.read_enhanced(bytes)
		[0x54, 0x41, 0x47, ..] => Id3.read_v1(bytes)
		[0x41, 0x50, 0x45, 0x54, 0x41, 0x47, 0x45, 0x58, ..] => Ape.read(bytes)
		[0x4C, 0x59, 0x52, 0x49, 0x43, 0x53, 0x42, 0x45, 0x47, 0x49, 0x4E, ..] => Lyrics3.read(bytes)
		[0x66, 0x4C, 0x61, 0x43, ..] => Flac.read(bytes)
		[_, _, _, _, 0x6D, 0x6F, 0x6F, 0x76, ..] => Mp4.read(bytes)
		_ => {
			kind: Unknown,
			size: bytes.len(),
			flags: [],
			warnings: ["region does not start with an ID3 or TAG header"],
			frames: [],
			clean: Model.empty_clean,
		}
	}

	# ID3v2

	read_v2 : List(U8) -> Model.Tag
	read_v2 = |raw| {
		major = Bytes.byte(raw, 3)
		revision = Bytes.byte(raw, 4)
		f = Bytes.byte(raw, 5)
		declared = Id3.syncsafe(raw, 6)
		available = Bytes.sat_sub(raw.len(), 10)
		stored = raw.sublist({ start: 10, len: U64.min(declared, available) })
		size_warning = Model.texts_if([(declared > available, "tag says ${declared.to_str()} bytes, region holds ${available.to_str()}")])
		flags = Id3.v2_tag_flags(major, f)
		unread = |why| {
			kind: Id3v2({ major, revision }),
			size: raw.len(),
			flags,
			warnings: size_warning.append(why),
			frames: [],
			clean: Model.empty_clean,
		}
		if major < 2 or major > 4 return unread("unsupported ID3v2 version, frames not read")
		if major == 2 and Id3.flag_set(f, 0x40) return unread("compressed ID3v2.2 tag, frames not read")
		# ID3v2.2 and 2.3 unsynchronize the whole tag; ID3v2.4 does it per frame.
		tag_unsync = Id3.flag_set(f, 0x80)
		body = if (tag_unsync and major < 4) Id3.resync(stored) else stored
		start =
			if (major == 3 and Id3.flag_set(f, 0x40))
				4 + Bytes.be32(body, 0)
			else if (major == 4 and Id3.flag_set(f, 0x40))
				Id3.syncsafe(body, 0)
			else
				0
		walked = Id3.read_frames(body, start, major, tag_unsync)
		frames = walked.frames
		ext_warning = Model.texts_if([(start > body.len(), "extended header runs past the tag; frames not read")])
		{
			kind: Id3v2({ major, revision }),
			size: raw.len(),
			flags,
			warnings: size_warning.concat(ext_warning).concat(walked.warnings).concat(Model.repeats(frames.map(|fr| fr.id).keep_if(Id3.single), "frame")),
			frames,
			clean: Id3.clean_v2(frames),
		}
	}

	v2_tag_flags : U8, U8 -> List(Str)
	v2_tag_flags = |major, f|
		Model.texts_if([
			(Id3.flag_set(f, 0x80), "unsynchronized"),
			(major == 2 and Id3.flag_set(f, 0x40), "compressed"),
			(major >= 3 and Id3.flag_set(f, 0x40), "extended-header"),
			(major >= 3 and Id3.flag_set(f, 0x20), "experimental"),
			(major == 4 and Id3.flag_set(f, 0x10), "footer"),
		])

	read_frames : List(U8), U64, U8, Bool -> { frames : List(Model.Frame), warnings : List(Str) }
	read_frames = |body, start, major, tag_unsync| {
		header = if (major == 2) 6 else 10
		var $pos = start
		var $frames = []
		while $pos + header <= body.len() {
			if $frames.len() >= Id3.max_frames return { frames: $frames, warnings: ["over ${Id3.max_frames.to_str()} frames; the rest of the tag not read"] }
			match Id3.frame_at(body, $pos, major, tag_unsync) {
				Read(frame, next) => {
					$frames = $frames.append(frame)
					$pos = next
				}
				End(warnings) => return { frames: $frames, warnings }
			}
		}
		{ frames: $frames, warnings: [] }
	}

	## The frame at `pos` and where the next one starts, or the end of the
	## frames, with a warning when they end early.
	frame_at : List(U8), U64, U8, Bool -> [Read(Model.Frame, U64), End(List(Str))]
	frame_at = |body, pos, major, tag_unsync| {
		n = body.len()
		header = if (major == 2) 6 else 10
		id_bytes = body.sublist({ start: pos, len: if (major == 2) 3 else 4 })
		if Bytes.byte(body, pos) == 0 return End([])
		# MPEG frame sync: the audio starts here, inside the tag's declared size.
		if Bytes.byte(body, pos) == 0xFF and Bytes.byte(body, pos + 1) >= 0xE0 return End(["audio starts at byte ${pos.to_str()}, inside the tag's declared size"])
		odd_id = !Id3.valid_id(id_bytes)
		if odd_id and !Id3.lands_on_frame(body, pos, major) return End(["unreadable frame ID at byte ${pos.to_str()}, rest of tag skipped"])
		size = Id3.frame_size(body, pos, major)
		f1 = if (major == 2) 0 else Bytes.byte(body, pos + 8)
		f2 = if (major == 2) 0 else Bytes.byte(body, pos + 9)
		data_start = pos + header
		room = Bytes.sat_sub(n, data_start)
		data = body.sublist({ start: data_start, len: U64.min(size, room) })
		parsed = Id3.read_frame(major, Bytes.latin1(id_bytes), size, f1, f2, data, tag_unsync)
		damage = Model.texts_if([
			(odd_id, "unreadable frame ID, kept because its size lands on the next frame"),
			(size > room, "frame says ${size.to_str()} bytes, ${room.to_str()} left in tag"),
		])
		Read({ ..parsed, warnings: parsed.warnings.concat(damage) }, data_start + size)
	}

	## The declared size of the frame at `pos`, by version.
	frame_size : List(U8), U64, U8 -> U64
	frame_size = |body, pos, major|
		if (major == 2)
			Bytes.be24(body, pos + 3)
		else if (major == 3)
			Bytes.be32(body, pos + 4)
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
		if next == body.len() return True
		if next + id_len > body.len() return False
		Bytes.byte(body, next) == 0 or Id3.valid_id(body.sublist({ start: next, len: id_len }))
	}

	## The most frames read from one tag, so a tag of millions of tiny frames
	## can't blow up the output.
	max_frames : U64
	max_frames = 4096

	## Frame sizes in ID3v2.4 are syncsafe, but some writers stored plain
	## 32-bit sizes. Take the plain size when a size byte has its top bit set,
	## or when only the plain size lands on the next frame.
	v24_frame_size : List(U8), U64 -> U64
	v24_frame_size = |body, pos| {
		safe = Id3.syncsafe(body, pos + 4)
		plain = Bytes.be32(body, pos + 4)
		top_bit = [4, 5, 6, 7].any(|k| Bytes.byte(body, pos + k) >= 0x80)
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
		else if (Bytes.byte(body, p) == 0)
			True
		else
			p + 4 <= n and Id3.valid_id(body.sublist({ start: p, len: 4 }))
	}

	read_frame : U8, Str, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_frame = |major, id, size, f1, f2, data, tag_unsync| match major {
		2 => { id, size, flags: [], warnings: [], body: Id3.read_body(major, id, data) }
		3 => Id3.read_v23_frame(id, size, f1, f2, data)
		_ => Id3.read_v24_frame(id, size, f1, f2, data, tag_unsync)
	}

	read_v23_frame : Str, U64, U8, U8, List(U8) -> Model.Frame
	read_v23_frame = |id, size, f1, f2, data| {
		compressed = Id3.flag_set(f2, 0x80)
		encrypted = Id3.flag_set(f2, 0x40)
		grouped = Id3.flag_set(f2, 0x20)
		flags = Model.texts_if([
			(Id3.flag_set(f1, 0x80), "discard-on-tag-change"),
			(Id3.flag_set(f1, 0x40), "discard-on-file-change"),
			(Id3.flag_set(f1, 0x20), "read-only"),
			(compressed, "compressed"),
			(encrypted, "encrypted"),
			(grouped, "grouped"),
		])
		skip = (if (compressed) 4 else 0) + (if (encrypted) 1 else 0) + (if (grouped) 1 else 0)
		body =
			if (encrypted)
				Encrypted
			else if (compressed)
				Compressed
			else
				Id3.read_body(3, id, data.drop_first(skip))
		{ id, size, flags, warnings: [], body }
	}

	read_v24_frame : Str, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_v24_frame = |id, size, f1, f2, data, tag_unsync| {
		grouped = Id3.flag_set(f2, 0x40)
		compressed = Id3.flag_set(f2, 0x08)
		encrypted = Id3.flag_set(f2, 0x04)
		unsync = Id3.flag_set(f2, 0x02)
		length_given = Id3.flag_set(f2, 0x01)
		flags = Model.texts_if([
			(Id3.flag_set(f1, 0x40), "discard-on-tag-change"),
			(Id3.flag_set(f1, 0x20), "discard-on-file-change"),
			(Id3.flag_set(f1, 0x10), "read-only"),
			(grouped, "grouped"),
			(compressed, "compressed"),
			(encrypted, "encrypted"),
			(unsync, "unsynchronized"),
			(length_given, "data-length"),
		])
		skip = (if (grouped) 1 else 0) + (if (encrypted) 1 else 0) + (if (length_given) 4 else 0)
		stored = data.drop_first(skip)
		# Unsynchronized data never holds 0xFF followed by 0xE0 or more; data that
		# does was written raw whatever the flag says, and is read as stored.
		flagged = unsync or tag_unsync
		raw_anyway = flagged and !Id3.looks_unsynchronized(stored)
		payload = if (flagged and !raw_anyway) Id3.resync(stored) else stored
		body =
			if (encrypted)
				Encrypted
			else if (compressed)
				Compressed
			else
				Id3.read_body(4, id, payload)
		warnings = Model.texts_if([(raw_anyway, "unsynchronization flag set, but the data was written raw; read as stored")])
		{ id, size, flags, warnings, body }
	}

	## True for frames a tag should hold once: text frames other than TXXX.
	## Comments, pictures and user-defined frames may repeat with different
	## descriptions.
	single : Str -> Bool
	single = |id| id.starts_with("T") and id != "TXXX" and id != "TXX"

	## True when `b` has no 0xFF followed by 0xE0 or more, as unsynchronized data must.
	looks_unsynchronized : List(U8) -> Bool
	looks_unsynchronized = |b| !List.map2(b, b.drop_first(1), |prev, x| prev == 0xFF and x >= 0xE0).contains(True)

	## The body of one frame, by what the frame ID says it holds.
	read_body : U8, Str, List(U8) -> Model.Body
	read_body = |major, raw_id, d| {
		id = if (major == 2) Names.v23_id(raw_id) else raw_id
		enc = Bytes.byte(d, 0)
		match id {
			_ if raw_id == "PIC" => {
				# ID3v2.2 pictures name the format in 3 bytes instead of a MIME type.
				format = Bytes.latin1(d.sublist({ start: 1, len: 3 }))
				desc = Id3.take_term(d, 5, enc)
				Picture({ mime: format, kind: Bytes.byte(d, 4).to_u32(), desc: Id3.decode(desc.value, enc), size: Bytes.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next) })
			}
			"TXXX" => {
				desc = Id3.take_term(d, 1, enc)
				UserText({ desc: Id3.decode(desc.value, enc), values: Id3.text_values(d.drop_first(desc.next), enc) })
			}
			_ if id.starts_with("T") => Text(Id3.text_values(d.drop_first(1), enc))
			"COMM" => Comment(Id3.read_note(d, enc))
			"USLT" => Lyrics(Id3.read_note(d, enc))
			"APIC" => {
				mime = Id3.take_term(d, 1, 0)
				desc = Id3.take_term(d, mime.next + 1, enc)
				Picture({ mime: Bytes.latin1(mime.value), kind: Bytes.byte(d, mime.next).to_u32(), desc: Id3.decode(desc.value, enc), size: Bytes.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next) })
			}
			"WXXX" => {
				desc = Id3.take_term(d, 1, enc)
				url = Id3.take_term(d, desc.next, 0)
				UserUrl({ desc: Id3.decode(desc.value, enc), url: Bytes.latin1(url.value) })
			}
			_ if id.starts_with("W") => Url(Bytes.latin1(Id3.take_term(d, 0, 0).value))
			"POPM" => {
				email = Id3.take_term(d, 0, 0)
				plays = d.drop_first(email.next + 1)
				Popularimeter({ email: Bytes.latin1(email.value), rating: Bytes.byte(d, email.next), count: Id3.counter(plays) })
			}
			"UFID" | "PRIV" => {
				owner = Id3.take_term(d, 0, 0)
				rest = d.drop_first(owner.next)
				Owned({ owner: Bytes.latin1(owner.value), size: rest.len(), preview: Id3.peek(rest) })
			}
			"GEOB" => {
				mime = Id3.take_term(d, 1, 0)
				file = Id3.take_term(d, mime.next, enc)
				desc = Id3.take_term(d, file.next, enc)
				Object({ mime: Bytes.latin1(mime.value), file: Id3.decode(file.value, enc), desc: Id3.decode(desc.value, enc), size: Bytes.sat_sub(d.len(), desc.next) })
			}
			_ => Unknown({ preview: Id3.peek(d) })
		}
	}

	## A COMM or USLT body: language, description, text.
	read_note : List(U8), U8 -> Model.Note
	read_note = |d, enc| {
		desc = Id3.take_term(d, 4, enc)
		text = Id3.take_term(d, desc.next, enc)
		{ lang: Bytes.latin1(d.sublist({ start: 1, len: 3 })), desc: Id3.decode(desc.value, enc), text: Id3.decode(text.value, enc) }
	}

	# ID3v1 and Enhanced TAG

	read_v1 : List(U8) -> Model.Tag
	read_v1 = |b| {
		v11 = b.len() >= 128 and Bytes.byte(b, 125) == 0 and Bytes.byte(b, 126) != 0
		title = Id3.v1_text(b, 3, 30)
		artist = Id3.v1_text(b, 33, 30)
		album = Id3.v1_text(b, 63, 30)
		year = Id3.v1_text(b, 93, 4)
		comment = Id3.v1_text(b, 97, if (v11) 28 else 30)
		track = Bytes.byte(b, 126).to_u64()
		genre_number = Bytes.byte(b, 127).to_u64()
		genre = if (genre_number == 255) "" else Names.genre(genre_number) ?? ""
		field = |id, value| { id, size: 0, flags: [], warnings: [], body: Field(value) }
		frames =
			[field("title", title), field("artist", artist), field("album", album), field("year", year), field("comment", comment)]
				.concat(if (v11) [field("track", track.to_str())] else [])
				.append(field("genre", if (genre_number == 255) "" else "${genre_number.to_str()} ${if (genre == "") "Unknown" else genre}"))
		{
			kind: Id3v1({ track: v11 }),
			size: b.len(),
			flags: [],
			warnings: if (b.len() < 128) ["ID3v1 tag is ${b.len().to_str()} bytes, not 128"] else [],
			frames,
			clean: {
				..Model.empty_clean,
				title: Model.text(title),
				artist: Model.text(artist),
				album: Model.text(album),
				date: Model.date_from(Model.text(year)),
				comment: Model.text(comment),
				track: if (v11) Model.position_of(Known(track), Missing) else Missing,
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
		speed = match Bytes.byte(b, 184) {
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
				..Model.empty_clean,
				title: Model.text(title),
				artist: Model.text(artist),
				album: Model.text(album),
				genres: if (genre == "") [] else [genre],
			},
		}
	}

	## Latin-1 text from a fixed field, cut at the first NUL, trailing spaces dropped.
	v1_text : List(U8), U64, U64 -> Str
	v1_text = |b, start, len| {
		field = b.sublist({ start, len })
		Bytes.latin1(field.keep_until(|x| x == 0)).trim_end()
	}

	# The clean record

	clean_v2 : List(Model.Frame) -> Model.Clean
	clean_v2 = |frames| {
		text = |ids| Id3.first_text(frames, ids)
		track = Model.position(text(["TRCK", "TRK"]))
		disc = Model.position(text(["TPOS", "TPA"]))
		date = Model.date_from(Id3.date_of(frames))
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
			compilation: Model.flag(text(["TCMP", "TCP"])),
			rating: match rating {
				Known(r) if r > 0 => Known(Popm(r))
				_ => Missing
			},
			composer: text(["TCOM", "TCM"]),
			grouping: text(["TIT1", "TT1"]),
			pictures: frames.keep_oks(Id3.picture_of).len(),
			lyrics: frames.any(|f| match f.body {
				Lyrics(n) => n.text.trim() != ""
				_ => False
			}),
		}
	}

	## The values of the first text frame among `ids` that has text, joined.
	first_text : List(Model.Frame), List(Str) -> Model.Opt(Str)
	first_text = |frames, ids|
		Model.opt(frames.keep_if(|f| ids.contains(f.id)).keep_oks(Id3.text_of).map(Model.joined).find_first(|v| v != ""))

	## A text frame's values.
	text_of : Model.Frame -> Try(List(Str), [NotText])
	text_of = |f| match f.body {
		Text(values) => Ok(values)
		_ => Err(NotText)
	}

	## TDRC in ID3v2.4; TYER with TDAT (DDMM) in ID3v2.3 and 2.2.
	date_of : List(Model.Frame) -> Model.Opt(Str)
	date_of = |frames| match Id3.first_text(frames, ["TDRC"]) {
		Known(d) => Known(d)
		Missing => match Id3.first_text(frames, ["TYER", "TYE"]) {
			Missing => Missing
			Known(year) => match Id3.first_text(frames, ["TDAT", "TDA"]) {
				Known(ddmm) if Id3.digits(ddmm, 4) and Id3.digits(year, 4) => {
					dm = ddmm.to_utf8()
					day = Str.from_utf8_lossy(dm.take_first(2))
					month = Str.from_utf8_lossy(dm.drop_first(2))
					time = match Id3.first_text(frames, ["TIME", "TIM"]) {
						Known(hhmm) if Id3.digits(hhmm, 4) => {
							hm = hhmm.to_utf8()
							"T${Str.from_utf8_lossy(hm.take_first(2))}:${Str.from_utf8_lossy(hm.drop_first(2))}"
						}
						_ => ""
					}
					Known("${year}-${month}-${day}${time}")
				}
				_ => Known(year)
			}
		}
	}

	## True when `s` is exactly `n` ASCII digits.
	digits : Str, U64 -> Bool
	digits = |s, n| {
		b = s.to_utf8()
		b.len() == n and b.all(|x| x >= 0x30 and x <= 0x39)
	}

	## Genre names from TCON. "(13)" and "13" are ID3v1 genre numbers, "(RX)"
	## and "(CR)" are Remix and Cover, "((" starts literal text, and text after
	## the references refines them, so "(4)Eurodisco" gives both names.
	genres_of : List(Model.Frame) -> List(Str)
	genres_of = |frames| {
		values = frames.keep_if(|f| f.id == "TCON" or f.id == "TCO").keep_oks(Id3.text_of).find_first(|vs| !vs.is_empty()) ?? []
		Model.distinct(values.join_map(|v| Id3.genre_names(v.trim())).keep_if(|name| name != ""))
	}

	genre_names : Str -> List(Str)
	genre_names = |v| {
		var $rest = v
		var $refs = []
		while $rest.starts_with("(") and !$rest.starts_with("((") {
			match $rest.drop_prefix("(").split_first(")") {
				Ok({ before, after }) => {
					$refs = $refs.append(Id3.genre_ref(before))
					$rest = after
				}
				Err(_) => break
			}
		}
		text = if ($rest.starts_with("((")) $rest.drop_prefix("(") else $rest
		if (text == "")
			$refs
		else if ($refs.is_empty())
			[Id3.genre_ref(text)]
		else
			$refs.append(text)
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
		notes = frames.keep_oks(Id3.comment_note).keep_if(|n| n.text != "")
		picked = match notes.find_first(|n| n.desc == "") {
			Ok(plain) => Ok(plain)
			Err(_) => notes.find_first(|n| !n.desc.starts_with("iTun"))
		}
		Model.opt(picked.map_ok(|n| n.text))
	}

	## A comment frame's description and trimmed text.
	comment_note : Model.Frame -> Try({ desc : Str, text : Str }, [NotComment])
	comment_note = |f| match f.body {
		Comment({ desc, text, .. }) => Ok({ desc, text: text.trim() })
		_ => Err(NotComment)
	}

	first_rating : List(Model.Frame) -> Model.Opt(U8)
	first_rating = |frames|
		Model.opt(
			frames.keep_oks(
				|f| match f.body {
					Popularimeter({ rating, .. }) => Ok(rating)
					_ => Err(NotRated)
				},
			).first(),
		)

	# Text

	## The values of a text frame: one per terminator-separated string, with
	## an empty trailing value from a final terminator dropped.
	text_values : List(U8), U8 -> List(Str)
	## In UTF-16 with a byte order mark, values after the first may leave the
	## mark out; they take the first value's byte order.
	text_values = |d, enc| {
		values = Id3.terms(d, if (enc == 1 or enc == 2) 2 else 1)
		rest_enc = match values.first() {
			Ok(first) if enc == 1 and first.starts_with([0xFE, 0xFF]) => 2
			_ => enc
		}
		values.map_with_index(|v, i| Id3.decode(v, if (i == 0) enc else rest_enc))
	}

	## The strings in `d` between terminators `width` NULs wide, UTF-16 ones
	## at even offsets. A final terminator ends the last string; it doesn't
	## start an empty one.
	terms : List(U8), U64 -> List(List(U8))
	terms = |d, width| {
		pieces = if (width == 1) d.split_on(0) else d.chunks_of(2).split_on([0, 0]).map(List.join)
		if (pieces.last() == Ok([])) pieces.drop_last(1) else pieces
	}

	## The string starting at `start`, up to its terminator (one NUL, or two
	## aligned NULs for UTF-16), and where the next string starts.
	take_term : List(U8), U64, U8 -> { value : List(U8), next : U64 }
	take_term = |d, start, enc| {
		width = if (enc == 1 or enc == 2) 2 else 1
		rest = d.drop_first(start)
		match Id3.term_at(rest, width) {
			Ok(i) => { value: rest.take_first(i), next: start + i + width }
			Err(_) => { value: rest, next: d.len() }
		}
	}

	## Where the first terminator in `d` starts: a NUL, or for UTF-16 two
	## NULs at an even offset.
	term_at : List(U8), U64 -> Try(U64, [NotFound])
	term_at = |d, width| {
		if width == 1 return d.find_first_index(|x| x == 0)
		var $index = 0
		while $index + 1 < d.len() {
			if Bytes.byte(d, $index) == 0 and Bytes.byte(d, $index + 1) == 0 return Ok($index)
			$index = $index + 2
		}
		Err(NotFound)
	}

	## Text in one of the four ID3v2 encodings: 0 Latin-1, 1 UTF-16 with a
	## byte order mark, 2 UTF-16BE, 3 UTF-8. UTF-16 without a mark reads as
	## little-endian, as most writers that leave it out mean.
	decode : List(U8), U8 -> Str
	decode = |bytes, enc| {
		# UTF-16 comes in pairs: a lone trailing byte is a writer's stray terminator.
		b = if ((enc == 1 or enc == 2) and bytes.len() % 2 == 1) bytes.drop_last(1) else bytes
		if (enc == 0)
			Bytes.latin1(b)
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

	## Printable ASCII as text, anything else as the first 16 bytes in hex.
	peek : List(U8) -> Str
	peek = |d| {
		head = d.take_first(32)
		if !d.is_empty() and head.all(|x| x >= 0x20 and x < 0x7F) {
			text = Str.from_utf8_lossy(head)
			if (d.len() > 32) "${text}..." else text
		} else {
			Bytes.hex(d)
		}
	}

	# Bytes

	## Four bytes of seven bits each, top bits ignored.
	syncsafe : List(U8), U64 -> U64
	syncsafe = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 128 + U8.bitwise_and(Bytes.byte(b, i + k), 0x7F).to_u64())

	## Undoes unsynchronization: every 0xFF 0x00 pair loses its 0x00.
	resync : List(U8) -> List(U8)
	resync = |b| {
		# A dropped byte is 0x00, never 0xFF, so looking back at the input
		# byte is the same as looking back at the output: FF 00 00 keeps one 00.
		b.fold_with_index(List.with_capacity(b.len()), |out, x, i| if (x == 0 and i > 0 and Bytes.byte(b, i - 1) == 0xFF) out else out.append(x))
	}

	## Frame IDs are capital letters and digits.
	valid_id : List(U8) -> Bool
	valid_id = |id| !id.is_empty() and id.all(|x| (x >= 0x41 and x <= 0x5A) or (x >= 0x30 and x <= 0x39))

	flag_set : U8, U8 -> Bool
	flag_set = |flags, bit| U8.bitwise_and(flags, bit) != 0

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
		Mp4 => "mp4"
		Unknown => "unknown"
	}

	## The version, as the JSON writes it: "2.3.0", "1.1", "TAG+", or empty.
	kind_version : Model.Kind -> Str
	kind_version = |k| match k {
		Id3v2({ major, revision }) => "2.${major.to_str()}.${revision.to_str()}"
		Id3v1({ track }) => if (track) "1.1" else "1.0"
		EnhancedTag => "TAG+"
		Ape(V1) | Lyrics3(V1) => "1"
		Ape(V2) | Lyrics3(V2) => "2"
		Ape(Other(n)) => n.to_str()
		Flac => ""
		Mp4 => ""
		Unknown => ""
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

	## What a field's judgment adds to the JSON: a fix with the raw text and
	## how, the raw text of an invalid value, or nothing.
	judged : Model.Field(a) -> [Repaired(Str, Str), Unusable(Str), Fine]
	judged = |f| match f {
		Fixed({ raw, how, .. }) => Repaired(raw, Model.fix_name(how))
		Invalid(raw) => Unusable(raw)
		_ => Fine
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
			.concat(n("track", Model.number_of(c.track)))
			.concat(n("track_total", Model.total_of(c.track)))
			.concat(n("disc", Model.number_of(c.disc)))
			.concat(n("disc_total", Model.total_of(c.disc)))
			.concat(s("date", Model.date_text(c)))
			.concat(n("year", Model.clean_year(c)))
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
					Known(r) => [("rating", JsonOut.num(Model.rating_value(r).to_u64()))]
					Missing => []
				},
			)
			.concat(
				match c.rating {
					Known(r) => [("stars", JsonOut.num(Model.stars(r).to_u64()))]
					Missing => []
				},
			)
			.concat(s("composer", c.composer))
			.concat(s("grouping", c.grouping))
			.concat(if (c.pictures == 0) [] else [("pictures", JsonOut.num(c.pictures))])
			.concat(if (c.lyrics) [("lyrics", JsonOut.bool(True))] else [])
		verdicts = [("date", Id3.judged(c.date)), ("track", Id3.judged(c.track)), ("disc", Id3.judged(c.disc))]
		fixed = verdicts.keep_oks(|(name, j)| match j { Repaired(raw, how) => Ok(JsonOut.obj([("field", JsonOut.str(name)), ("raw", JsonOut.str(raw)), ("how", JsonOut.str(how))])), _ => Err(None) })
		invalid = verdicts.keep_oks(|(name, j)| match j { Unusable(raw) => Ok(JsonOut.obj([("field", JsonOut.str(name)), ("raw", JsonOut.str(raw))])), _ => Err(None) })
		JsonOut.obj(
			pairs
				.concat(if (fixed.is_empty()) [] else [("fixed", JsonOut.arr(fixed))])
				.concat(if (invalid.is_empty()) [] else [("invalid", JsonOut.arr(invalid))]),
		)
	}
}


# Tests. Fixtures are built here from synthetic text.

expect Id3.resync([0xFF, 0x00, 0xE0, 0x01, 0xFF, 0x00, 0x00]) == [0xFF, 0xE0, 0x01, 0xFF, 0x00]
expect Id3.syncsafe([0x00, 0x00, 0x02, 0x01], 0) == 257
expect Bytes.latin1([0x63, 0x61, 0x66, 0xE9]) == "caf\u(e9)"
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
expect Model.popm_stars(196) == 4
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
		and Model.number_of(c.track) == Known(3)
		and Model.total_of(c.track) == Known(12)
		and c.genres == ["Rock"]
		and c.comment == Known("a note")
		and Model.date_text(c) == Known("1999-12-24")
		and Model.clean_year(c) == Known(1999)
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
		and Model.date_text(t.clean) == Known("2001-02-03")
		and Model.clean_year(t.clean) == Known(2001)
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
		and Model.number_of(t.clean.track) == Known(7)
		and Model.clean_year(t.clean) == Known(1987)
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

# A play counter longer than 8 bytes is held at the largest U64, not overflowed.
expect Id3.counter(List.repeat(0xFF, 9)) == U64.highest
expect Id3.counter([1, 0]) == 256

# An APE tag with a footer and no header still reads as APE.
expect {
	item = |key, value| [value.count_utf8_bytes().to_u8_wrap(), 0, 0, 0, 0, 0, 0, 0].concat(key.to_utf8()).concat([0]).concat(value.to_utf8())
	items = item("Title", "Footer Only")
	size = items.len() + 32
	footer = "APETAGEX".to_utf8().concat([0xD0, 0x07, 0, 0, size.to_u8_wrap(), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]).concat(List.repeat(0, 8))
	t = Id3.read(items.concat(footer))
	t.kind == Ape(V2) and t.clean.title == Known("Footer Only")
}

# Values after the first take its byte order when they have no mark.
expect Id3.text_values([0xFE, 0xFF, 0, 0x41, 0, 0, 0, 0x42], 1) == ["A", "B"]

# A lone trailing byte in UTF-16 is dropped, not read as a broken character.
expect Id3.decode([0xFF, 0xFE, 0x41, 0, 0x42, 0, 0], 1) == "AB"

# Data with 0xFF then 0xE0 or more was never unsynchronized.
expect Id3.looks_unsynchronized([0xFF, 0x00, 0xE0]) and !Id3.looks_unsynchronized([0xFF, 0xD8, 0xFF, 0xE0])

# POPM 0 means unrated.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("POPM", "a@b".to_utf8().concat([0, 0]))
	t = Id3.read([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	t.clean.rating == Missing
}

# TDAT that isn't four digits leaves the date at the year.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TYER", [0].concat("2001".to_utf8())).concat(frame("TDAT", [0].concat("ab12".to_utf8())))
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	Model.date_text(t.clean) == Known("2001")
}

# An extended header that claims more than the tag holds is named.
expect {
	body = [0, 0, 0, 0x7F, 0, 0]
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0x40, 0, 0, 0, body.len().to_u8_wrap()].concat(body))
	t.warnings.contains("extended header runs past the tag; frames not read")
}

# A date that isn't one stays out of the clean record, and the JSON names it.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TDRC", [0].concat("2006 / 2016".to_utf8()))
	t = Id3.read([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	t.clean.date == Invalid("2006 / 2016") and Id3.parse([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)).contains("\"invalid\":[{\"field\":\"date\",\"raw\":\"2006 / 2016\"}]")
}

# ID3v2.3 TYER, TDAT and TIME make one date.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TYER", [0].concat("2001".to_utf8())).concat(frame("TDAT", [0].concat("0302".to_utf8()))).concat(frame("TIME", [0].concat("1430".to_utf8())))
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	Model.date_text(t.clean) == Known("2001-02-03T14:30")
}

# A repaired field is in the clean record, and `fixed` names the repair.
expect {
	date = Model.date_from(Known("2004"))
	match date {
		Known(value) => {
			json = Id3.clean_json({ ..Model.empty_clean, date: Fixed({ value, raw: "2004\u(0)", how: TrimmedNul }) })
			json == "{\"date\":\"2004\",\"year\":2004,\"fixed\":[{\"field\":\"date\",\"raw\":\"2004\\u0000\",\"how\":\"trimmed-nul\"}]}"
		}
		_ => False
	}
}
