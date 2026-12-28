## Reads one ID3 tag region (ID3v2, Enhanced TAG or ID3v1) into a typed tag.
##
## A region is the bytes of a single tag, as the host found it in the file:
## an ID3v2 tag from its "ID3" header (footer included), the 128 bytes of an
## ID3v1 tag, or the 227 bytes of an Enhanced TAG. Nothing here trusts a size
## field: every read is bounds-checked, a bad frame becomes an error on that
## frame, and parsing goes on with the next one.

import Bytes
import Model
import Names
import Traktor

Id3 :: [].{

	## The signatures that start an ID3v2 tag, an ID3v1 tag and an Enhanced TAG.
	id3_magic : List(U8)
	id3_magic = "ID3".to_utf8()

	tag_magic : List(U8)
	tag_magic = "TAG".to_utf8()

	enhanced_magic : List(U8)
	enhanced_magic = "TAG+".to_utf8()

	## The typed tag for one ID3 region: ID3v2, Enhanced TAG or ID3v1.
	read : List(U8) -> Model.Tag
	read = |bytes| match bytes {
		_ if bytes.starts_with(Id3.id3_magic) => Id3.read_v2(bytes)
		_ if bytes.starts_with(Id3.enhanced_magic) => Id3.read_enhanced(bytes)
		_ if bytes.starts_with(Id3.tag_magic) => Id3.read_v1(bytes)
		_ => Model.unknown(bytes, "region does not start with an ID3 or TAG header")
	}

	## A POPM play counter: a big-endian number of any length, held at the
	## largest U64 when it has more than 8 bytes of value.
	counter : List(U8) -> U64
	counter = |bytes| bytes.fold_until(0, |n, b| if (n > U64.highest // 256) Break(U64.highest) else Continue(n * 256 + b.to_u64()))


	# ID3v2

	## The length of the tag header (ID3v2 section 3.1).
	tag_header : U64
	tag_header = 10

	## Tag header flag bits (ID3v2 section 3.1). ID3v2.2 uses the second bit
	## for compression, later versions for an extended header.
	tag_bits : { unsync : U8, v22_compressed : U8, extended_header : U8, experimental : U8, footer : U8 }
	tag_bits = { unsync: 0x80, v22_compressed: 0x40, extended_header: 0x40, experimental: 0x20, footer: 0x10 }

	## Frame status and format flag bits (the frame header flags of section
	## 3.3 in ID3v2.3, 4.1 in ID3v2.4), which the two versions place differently.
	FrameBits : {
		discard_on_tag_change : U8, discard_on_file_change : U8, read_only : U8,
		grouped : U8, compressed : U8, encrypted : U8, unsync : U8, length_given : U8,
	}

	v23_bits : FrameBits
	v23_bits = { discard_on_tag_change: 0x80, discard_on_file_change: 0x40, read_only: 0x20, compressed: 0x80, encrypted: 0x40, grouped: 0x20, unsync: 0, length_given: 0 }

	v24_bits : FrameBits
	v24_bits = { discard_on_tag_change: 0x40, discard_on_file_change: 0x20, read_only: 0x10, grouped: 0x40, compressed: 0x08, encrypted: 0x04, unsync: 0x02, length_given: 0x01 }

	## The lengths of the fields a format flag adds before a frame's data: the
	## decompressed size or data length indicator, the encryption method and
	## the group identifier.
	decompressed_len : U64
	decompressed_len = 4

	method_len : U64
	method_len = 1

	group_len : U64
	group_len = 1

	## The length of a frame header: ID, size and, from ID3v2.3 on, two flag bytes.
	frame_header : U8 -> U64
	frame_header = |major| if (major == 2) 6 else 10

	## The length of a frame ID.
	frame_id_len : U8 -> U64
	frame_id_len = |major| if (major == 2) 3 else 4

	read_v2 : List(U8) -> Model.Tag
	read_v2 = |raw| {
		major = Bytes.byte(raw, 3)
		revision = Bytes.byte(raw, 4)
		f = Bytes.byte(raw, 5)
		declared = Id3.syncsafe(raw, 6)
		available = Bytes.sat_sub(raw.len(), Id3.tag_header)
		stored = raw.sublist({ start: Id3.tag_header, len: U64.min(declared, available) })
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
		if major == 2 and Id3.flag_set(f, Id3.tag_bits.v22_compressed) return unread("compressed ID3v2.2 tag, frames not read")
		# ID3v2.2 and 2.3 unsynchronize the whole tag; ID3v2.4 does it per frame.
		tag_unsync = Id3.flag_set(f, Id3.tag_bits.unsync)
		body = if (tag_unsync and major < 4) Id3.resync(stored) else stored
		# ID3v2.3's extended header size leaves out the size field itself.
		start = match (major, Id3.flag_set(f, Id3.tag_bits.extended_header)) {
			(3, True) => 4 + Bytes.be32(body, 0)
			(4, True) => Id3.syncsafe(body, 0)
			_ => 0
		}
		walked = Id3.read_frames(body, start, major, tag_unsync)
		# A frame too big to read gives the size it takes in the stored bytes,
		# which a reader of the file meets at its offset; in a tag
		# unsynchronized as a whole that is more than its resynchronized size.
		stored_size = |fr| match fr.body {
			TooBig(big) if tag_unsync and major < 4 => {
				end = fr.offset + fr.size
				match Id3.stored_positions(stored, [Bytes.sat_sub(end, big.size), end]) {
					[from, to] => { ..fr, body: TooBig({ ..big, size: Bytes.sat_sub(to, from) }) }
					_ => fr
				}
			}
			_ => fr
		}
		sized = walked.frames.map(stored_size)
		# Frames say where their data starts in the body; past the header,
		# and past the bytes resync dropped, is where it starts in the region.
		data_starts = sized.map(|fr| fr.offset)
		places = if (tag_unsync and major < 4) Id3.stored_positions(stored, data_starts) else data_starts
		frames = List.map2(sized, places, |fr, place| { ..fr, offset: Id3.tag_header + place })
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
			(Id3.flag_set(f, Id3.tag_bits.unsync), "unsynchronized"),
			(major == 2 and Id3.flag_set(f, Id3.tag_bits.v22_compressed), "compressed"),
			(major >= 3 and Id3.flag_set(f, Id3.tag_bits.extended_header), "extended-header"),
			(major >= 3 and Id3.flag_set(f, Id3.tag_bits.experimental), "experimental"),
			(major == 4 and Id3.flag_set(f, Id3.tag_bits.footer), "footer"),
		])

	read_frames : List(U8), U64, U8, Bool -> { frames : List(Model.Frame), warnings : List(Str) }
	read_frames = |body, start, major, tag_unsync| {
		header = Id3.frame_header(major)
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
		header = Id3.frame_header(major)
		id_bytes = body.sublist({ start: pos, len: Id3.frame_id_len(major) })
		if Bytes.byte(body, pos) == 0 return End([])
		# MPEG frame sync: the audio starts here, inside the tag's declared size.
		if Bytes.is_frame_sync(Bytes.byte(body, pos), Bytes.byte(body, pos + 1)) return End(["audio starts at byte ${pos.to_str()}, inside the tag's declared size"])
		odd_id = !Id3.valid_id(id_bytes)
		if odd_id and !Id3.lands_on_frame(body, pos, major) return End(["unreadable frame ID at byte ${pos.to_str()}, rest of tag skipped"])
		size = Id3.frame_size(body, pos, major)
		f1 = if (major == 2) 0 else Bytes.byte(body, pos + 8)
		f2 = if (major == 2) 0 else Bytes.byte(body, pos + 9)
		data_start = pos + header
		room = Bytes.sat_sub(n, data_start)
		data = body.sublist({ start: data_start, len: U64.min(size, room) })
		parsed = Id3.read_frame(major, Bytes.latin1(id_bytes), data_start, size, f1, f2, data, tag_unsync)
		damage = Model.texts_if([
			(odd_id, "unreadable frame ID, kept because its size lands on the next frame"),
			(size > room, "frame says ${size.to_str()} bytes, ${room.to_str()} left in tag"),
		])
		Read({ ..parsed, warnings: parsed.warnings.concat(damage) }, data_start + size)
	}

	## The declared size of the frame at `pos`, by version.
	frame_size : List(U8), U64, U8 -> U64
	frame_size = |body, pos, major| match major {
		2 => Bytes.be24(body, pos + 3)
		3 => Bytes.be32(body, pos + 4)
		_ => Id3.v24_frame_size(body, pos)
	}

	## True when the frame at `pos`, read by its declared size, ends exactly
	## at the tag's end, at padding, or at a frame with a valid ID: a frame
	## whose ID is junk but whose size fits like that can be stepped over.
	lands_on_frame : List(U8), U64, U8 -> Bool
	lands_on_frame = |body, pos, major| {
		id_len = Id3.frame_id_len(major)
		next = pos + Id3.frame_header(major) + Id3.frame_size(body, pos, major)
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
		top_bit = [4, 5, 6, 7].any(|k| Bytes.byte(body, pos + k) >= Bytes.high_bit)
		match (safe == plain, top_bit) {
			(True, _) => safe
			(_, True) => plain
			_ if Id3.frame_or_end_at(body, pos + Id3.frame_header(4) + safe) => safe
			_ if Id3.frame_or_end_at(body, pos + Id3.frame_header(4) + plain) => plain
			_ => safe
		}
	}

	frame_or_end_at : List(U8), U64 -> Bool
	frame_or_end_at = |body, p| match body.sublist({ start: p, len: Id3.frame_id_len(4) }) {
		# Empty only at or past the end.
		[] => p == body.len()
		[0, ..] => True
		id if id.len() == Id3.frame_id_len(4) => Id3.valid_id(id)
		_ => False
	}

	## One frame from its ID, where its data starts, its size, its flag bytes
	## and its data.
	read_frame : U8, Str, U64, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_frame = |major, id, offset, size, f1, f2, data, tag_unsync| match major {
		2 => {
			got = match Id3.oversized(2, id, data, Id3.tag_unsync_of(tag_unsync)) {
				Ok(big) => big
				Err(Fits) => Id3.read_body(major, id, data)
			}
			{ id, offset, size, flags: [], warnings: got.warnings, encoding: got.encoding, body: got.body }
		}
		3 => Id3.read_v23_frame(id, offset, size, f1, f2, data, tag_unsync)
		_ => Id3.read_v24_frame(id, offset, size, f1, f2, data, tag_unsync)
	}

	## How a tag that unsynchronizes as a whole stores its frames.
	tag_unsync_of : Bool -> Model.Unsync
	tag_unsync_of = |tag_unsync| if (tag_unsync) TagUnsynchronized else NotUnsynchronized

	## The status flags of a frame's first flag byte, each paired with its name.
	status_flags : U8, FrameBits -> List((Bool, Str))
	status_flags = |f1, bits| [
		(Id3.flag_set(f1, bits.discard_on_tag_change), "discard-on-tag-change"),
		(Id3.flag_set(f1, bits.discard_on_file_change), "discard-on-file-change"),
		(Id3.flag_set(f1, bits.read_only), "read-only"),
	]

	read_v23_frame : Str, U64, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_v23_frame = |id, offset, size, f1, f2, data, tag_unsync| {
		bits = Id3.v23_bits
		compressed = Id3.flag_set(f2, bits.compressed)
		encrypted = Id3.flag_set(f2, bits.encrypted)
		grouped = Id3.flag_set(f2, bits.grouped)
		flags = Model.texts_if(Id3.status_flags(f1, bits).concat([
			(compressed, "compressed"),
			(encrypted, "encrypted"),
			(grouped, "grouped"),
		]))
		skip = (if (compressed) Id3.decompressed_len else 0) + (if (encrypted) Id3.method_len else 0) + (if (grouped) Id3.group_len else 0)
		stored = data.drop_first(skip)
		got = match (encrypted, compressed, Id3.oversized(3, id, stored, Id3.tag_unsync_of(tag_unsync))) {
			(True, _, _) => { body: Encrypted, encoding: Missing, warnings: [] }
			(_, True, _) => { body: Compressed({ decompressed: Known(Bytes.be32(data, 0)), data: stored }), encoding: Missing, warnings: [] }
			(_, _, Ok(big)) => big
			(_, _, Err(Fits)) => Id3.read_body(3, id, stored)
		}
		{ id, offset, size, flags, warnings: got.warnings, encoding: got.encoding, body: got.body }
	}

	read_v24_frame : Str, U64, U64, U8, U8, List(U8), Bool -> Model.Frame
	read_v24_frame = |id, offset, size, f1, f2, data, tag_unsync| {
		bits = Id3.v24_bits
		grouped = Id3.flag_set(f2, bits.grouped)
		compressed = Id3.flag_set(f2, bits.compressed)
		encrypted = Id3.flag_set(f2, bits.encrypted)
		unsync = Id3.flag_set(f2, bits.unsync)
		length_given = Id3.flag_set(f2, bits.length_given)
		flags = Model.texts_if(Id3.status_flags(f1, bits).concat([
			(grouped, "grouped"),
			(compressed, "compressed"),
			(encrypted, "encrypted"),
			(unsync, "unsynchronized"),
			(length_given, "data-length"),
		]))
		skip = (if (grouped) Id3.group_len else 0) + (if (encrypted) Id3.method_len else 0) + (if (length_given) Id3.decompressed_len else 0)
		stored = data.drop_first(skip)
		stored_unsync = match (unsync, tag_unsync) {
			(True, _) => FrameUnsynchronized
			(_, True) => TagUnsynchronized
			_ => NotUnsynchronized
		}
		# A frame of text too big to read is left as stored, never resynchronized.
		if !encrypted and !compressed {
			match Id3.oversized(4, id, stored, stored_unsync) {
				Ok(big) => return { id, offset, size, flags, warnings: [], encoding: big.encoding, body: big.body }
				Err(Fits) => {}
			}
		}
		# Unsynchronized data never holds 0xFF followed by 0xE0 or more; data that
		# does was written raw whatever the flag says, and is read as stored.
		flagged = unsync or tag_unsync
		raw_anyway = flagged and !Id3.looks_unsynchronized(stored)
		payload = if (flagged and !raw_anyway) Id3.resync(stored) else stored
		# The data length indicator, when given, is the size once decompressed.
		declared = if (length_given) Known(Id3.syncsafe(data, skip - Id3.decompressed_len)) else Missing
		got = match (encrypted, compressed) {
			(True, _) => { body: Encrypted, encoding: Missing, warnings: [] }
			(_, True) => { body: Compressed({ decompressed: declared, data: payload }), encoding: Missing, warnings: [] }
			_ => Id3.read_body(4, id, payload)
		}
		warnings = got.warnings.concat(Model.texts_if([(raw_anyway, "unsynchronization flag set, but the data was written raw; read as stored")]))
		{ id, offset, size, flags, warnings, encoding: got.encoding, body: got.body }
	}

	## For a frame of text over Model.max_text bytes, a body that says it is
	## too big, with its size and how it is stored, and the encoding its first
	## byte declares, except for a URL, which declares none. Err for frames
	## that fit, or that hold no text.
	oversized : U8, Str, List(U8), Model.Unsync -> Try({ body : Model.Body, encoding : Model.Opt(Model.TextEncoding), warnings : List(Str) }, [Fits])
	oversized = |major, raw_id, d, unsync| {
		id = if (major == 2) Names.v23_id(raw_id) else raw_id
		if d.len() <= Model.max_text or !Id3.holds_text(id) return Err(Fits)
		Ok({ body: TooBig({ size: d.len(), unsync }), encoding: if (id.starts_with("W")) Missing else Id3.declared_encoding(d), warnings: [] })
	}

	## True for frames whose whole body is read as text: text and user text
	## frames, comments, lyrics and URLs. Pictures and other binary frames
	## are never copied whole into the output.
	holds_text : Str -> Bool
	holds_text = |id| id.starts_with("T") or id.starts_with("W") or ["COMM", "USLT", "GRP1", "MVNM", "MVIN"].contains(id)

	## A text frame's body read with its values checked and repaired; Err for
	## frames that aren't plain text.
	repaired_body : U8, Str, List(U8) -> Try(Model.Body, [NotText])
	repaired_body = |major, raw_id, d| {
		id = if (major == 2) Names.v23_id(raw_id) else raw_id
		# iTunes writes the grouping and the movement in text frames whose IDs
		# don't start with T.
		if id == "TXXX" or !(id.starts_with("T") or ["GRP1", "MVNM", "MVIN"].contains(id)) return Err(NotText)
		enc = Bytes.byte(d, 0)
		raw = Id3.terms(d.drop_first(1), Id3.term_width(enc))
		first = raw.first() ?? []
		Ok(Text(raw.map_with_index(|v, i| if (i == 0) Id3.decode_checked(v, enc, major) else Id3.decode_later(first, v, enc, major))))
	}

	## A value after a frame's first, checked and repaired like the first,
	## except that in UTF-16 with a byte order mark a value without its own
	## mark takes the first value's byte order. The standard allows that, so
	## it is no repair.
	decode_later : List(U8), List(U8), U8, U8 -> Model.TextValue
	decode_later = |first, v, enc, major| match Id3.later_encoding(first, v, enc) {
		1 if !Id3.has_bom(v) => Id3.undo_double_utf8(Model.plain(Id3.decode(v, 1)), v)
		later => Id3.decode_checked(v, later, major)
	}

	## The encoding a value after a frame's first is read in. In UTF-16 with a
	## byte order mark (1), a value with its own mark is read by it, and one
	## without takes the first value's byte order: big-endian (2) after a
	## big-endian mark, else little-endian, which is how 1 reads a value with
	## no mark.
	later_encoding : List(U8), List(U8), U8 -> U8
	later_encoding = |first, v, enc| match enc {
		1 if !Id3.has_bom(v) and first.starts_with(Bytes.bom_be) => 2
		_ => enc
	}

	## True when UTF-16 text starts with a byte order mark.
	has_bom : List(U8) -> Bool
	has_bom = |b| b.starts_with(Bytes.bom_le) or b.starts_with(Bytes.bom_be)

	## Text in its declared encoding, checked, and repaired when the bytes
	## show the declaration was wrong: Latin-1 that is really UTF-8 or
	## Windows-1252, UTF-16 without a byte order mark, UTF-8 marked in
	## ID3v2.3 (which allows only Latin-1 and UTF-16), and UTF-8 encoded
	## twice. The repair keeps the stored bytes and the declared reading, and
	## says how it was fixed. UTF-8 encoded twice in a field already read as
	## UTF-8 keeps that UTF-8 reading as its stored text, since the double
	## encoding is undone from it.
	decode_checked : List(U8), U8, U8 -> Model.TextValue
	decode_checked = |b, enc, major| {
		declared = Id3.decode(b, enc)
		repaired = |text, how| { text, repair: Known({ stored: declared, bytes: b, how }) }
		first = match enc {
			0 if !b.all(Bytes.is_ascii) =>
				match Str.from_utf8(b) {
					Ok(text) => repaired(text, Utf8AsLatin1)
					Err(_) if b.any(Bytes.is_c1) => repaired(Bytes.windows1252(b), Windows1252AsLatin1)
					Err(_) => Model.plain(declared)
				}
			1 if b.len() >= 2 and !Id3.has_bom(b) => repaired(declared, Utf16WithoutBom)
			3 if major < 4 => repaired(declared, Utf8InId3v23)
			_ => Model.plain(declared)
		}
		Id3.undo_double_utf8(first, b)
	}

	## A value read from the bytes `b`, with UTF-8 encoded twice undone. The
	## repair keeps the value's text as its stored text, since the double
	## encoding is undone from it.
	undo_double_utf8 : Model.TextValue, List(U8) -> Model.TextValue
	undo_double_utf8 = |value, b| match Bytes.undo_double_utf8(value.text) {
		Ok(fixed) => { text: fixed, repair: Known({ stored: value.text, bytes: b, how: DoubleEncodedUtf8 }) }
		Err(_) => value
	}

	## True for frames a tag should hold once: text frames other than TXXX.
	## Comments, pictures and user-defined frames may repeat with different
	## descriptions.
	single : Str -> Bool
	single = |id| id.starts_with("T") and id != "TXXX" and id != "TXX"

	## True when `b` has no 0xFF followed by 0xE0 or more, as unsynchronized data must.
	looks_unsynchronized : List(U8) -> Bool
	looks_unsynchronized = |b| !List.map2(b, b.drop_first(1), |prev, x| Bytes.is_frame_sync(prev, x)).contains(True)

	## The body of one frame, by what the frame ID says it holds, for a frame
	## of text values the encoding its first byte declares, and warnings about
	## data the body couldn't decode.
	read_body : U8, Str, List(U8) -> { body : Model.Body, encoding : Model.Opt(Model.TextEncoding), warnings : List(Str) }
	read_body = |major, raw_id, d| {
		body = Id3.repaired_body(major, raw_id, d) ?? Id3.plain_body(major, raw_id, d)
		encoding = match body {
			Text(_) | UserText(_) | Comment(_) | Lyrics(_) => Id3.declared_encoding(d)
			_ => Missing
		}
		match body {
			Owned({ owner, size, .. }) if owner == "TRAKTOR4" and raw_id == "PRIV" =>
				match Traktor.decode(d.take_last(size)) {
					Ok(analysis) => { body: Traktor({ size, analysis }), encoding, warnings: [] }
					Err(damage) => { body, encoding, warnings: ["Traktor data could not be read: ${Traktor.why(damage)}"] }
				}
			_ => { body, encoding, warnings: [] }
		}
	}

	## The encoding a frame's first byte names: 0 Latin-1, 1 UTF-16 with a
	## byte order mark, 2 UTF-16BE, 3 UTF-8. Any other byte names none.
	declared_encoding : List(U8) -> Model.Opt(Model.TextEncoding)
	declared_encoding = |d| match d {
		[0, ..] => Known(Latin1)
		[1, ..] => Known(Utf16)
		[2, ..] => Known(Utf16Be)
		[3, ..] => Known(Utf8)
		_ => Missing
	}

	## The body of a frame that holds no text needing repair.
	plain_body : U8, Str, List(U8) -> Model.Body
	plain_body = |major, raw_id, d| {
		id = if (major == 2) Names.v23_id(raw_id) else raw_id
		enc = Bytes.byte(d, 0)
		match id {
			_ if raw_id == "PIC" => {
				# ID3v2.2 pictures name the format in 3 bytes instead of a MIME type.
				# The picture type byte follows it, then the description.
				format = Bytes.latin1(d.sublist({ start: 1, len: Id3.format_len }))
				type_at = 1 + Id3.format_len
				desc = Id3.take_term(d, type_at + 1, enc)
				Picture({ mime: format, kind: Bytes.byte(d, type_at).to_u32(), desc: Id3.decode(desc.value, enc), size: Bytes.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next), after: Id3.after_image(d.drop_first(desc.next)) })
			}
			"TXXX" => {
				desc = Id3.take_term(d, 1, enc)
				UserText({ desc: Id3.decode(desc.value, enc), values: Id3.text_values(d.drop_first(desc.next), enc).map(Model.plain) })
			}
			_ if id.starts_with("T") => Text(Id3.text_values(d.drop_first(1), enc).map(Model.plain))
			"COMM" => Comment(Id3.read_note(d, enc, major))
			"USLT" => Lyrics(Id3.read_note(d, enc, major))
			"APIC" => {
				mime = Id3.take_term(d, 1, 0)
				desc = Id3.take_term(d, mime.next + 1, enc)
				Picture({ mime: Bytes.latin1(mime.value), kind: Bytes.byte(d, mime.next).to_u32(), desc: Id3.decode(desc.value, enc), size: Bytes.sat_sub(d.len(), desc.next), data: d.drop_first(desc.next), after: Id3.after_image(d.drop_first(desc.next)) })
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

	## What a picture frame holds past its image's own end: the byte count,
	## and the frames there, walked with ID3v2.3 or ID3v2.4 sizes, whichever
	## reads more. Missing when the frame ends like an image, when the image's
	## end can't be found, or when only zero bytes follow it, which is
	## padding.
	after_image : List(U8) -> Model.Opt({ size : U64, frames : List(Str) })
	after_image = |image| {
		if Bytes.ends_like_image(image) return Missing
		match Bytes.image_end(image) {
			Known(end) if image.drop_first(end).any(|x| x != 0) => {
				rest = image.drop_first(end)
				plain = Id3.frame_ids(rest, 3)
				safe = Id3.frame_ids(rest, 4)
				Known({ size: rest.len(), frames: if (plain.len() >= safe.len()) plain else safe })
			}
			_ => Missing
		}
	}

	## The IDs of the frames that follow one another in `b`, after any zero
	## bytes it starts with, up to the first header that isn't a frame. A
	## frame cut off by the end of `b` still counts, and ends the walk.
	## `major` is 3 or 4: an ID3v2.2 frame's size is three bytes.
	frame_ids : List(U8), U8 -> List(Str)
	frame_ids = |b, major| {
		var $pos = b.find_first_index(|x| x != 0) ?? b.len()
		var $ids = []
		header = Id3.frame_header(major)
		while $pos + header <= b.len() and $ids.len() < Id3.max_frames {
			id = b.sublist({ start: $pos, len: Id3.frame_id_len(major) })
			size = if (major == 4) Id3.syncsafe(b, $pos + 4) else Bytes.be32(b, $pos + 4)
			if !Id3.valid_id(id) or size == 0 break
			$ids = $ids.append(Bytes.latin1(id))
			$pos = $pos + header + size
		}
		$ids
	}

	## The length of the language code in COMM and USLT, and of the image
	## format name in an ID3v2.2 PIC (ID3v2.2 sections 4.11 and 4.15).
	lang_len : U64
	lang_len = 3

	format_len : U64
	format_len = 3

	## A COMM or USLT body: language, description, and the text, checked and
	## repaired like a text frame's values.
	read_note : List(U8), U8, U8 -> Model.Note
	read_note = |d, enc, major| {
		desc = Id3.take_term(d, 1 + Id3.lang_len, enc)
		text = Id3.take_term(d, desc.next, enc)
		{ lang: Bytes.latin1(d.sublist({ start: 1, len: Id3.lang_len })), desc: Id3.decode(desc.value, enc), text: Id3.decode_checked(text.value, enc, major) }
	}

	# ID3v1 and Enhanced TAG

	## Where a fixed field sits in its tag.
	Span : { at : U64, len : U64 }

	## The fields of an ID3v1 tag (id3.org/ID3v1). In version 1.1 a zero byte
	## and a track number take the comment's last two bytes.
	v1_layout : {
		size : U64, title : Span, artist : Span, album : Span, year : Span, comment : Span,
		v11_comment_len : U64, zero_at : U64, track_at : U64, genre_at : U64,
	}
	v1_layout = {
		size: 128,
		title: { at: 3, len: 30 },
		artist: { at: 33, len: 30 },
		album: { at: 63, len: 30 },
		year: { at: 93, len: 4 },
		comment: { at: 97, len: 30 },
		v11_comment_len: 28,
		zero_at: 125,
		track_at: 126,
		genre_at: 127,
	}

	## The genre number of an ID3v1 tag that names no genre.
	no_genre : U64
	no_genre = 255

	## The fields of an Enhanced TAG, the "TAG+" block before an ID3v1 tag,
	## which the ID3v1 specification leaves out.
	enhanced_layout : {
		size : U64, title : Span, artist : Span, album : Span, speed_at : U64,
		genre : Span, start : Span, end : Span,
	}
	enhanced_layout = {
		size: 227,
		title: { at: 4, len: 60 },
		artist: { at: 64, len: 60 },
		album: { at: 124, len: 60 },
		speed_at: 184,
		genre: { at: 185, len: 30 },
		start: { at: 215, len: 6 },
		end: { at: 221, len: 6 },
	}

	read_v1 : List(U8) -> Model.Tag
	read_v1 = |b| {
		at = Id3.v1_layout
		v11 = b.len() >= at.size and Bytes.byte(b, at.zero_at) == 0 and Bytes.byte(b, at.track_at) != 0
		title = Id3.v1_text(b, at.title)
		artist = Id3.v1_text(b, at.artist)
		album = Id3.v1_text(b, at.album)
		year = Id3.v1_text(b, at.year)
		comment = Id3.v1_text(b, if (v11) { at: at.comment.at, len: at.v11_comment_len } else at.comment)
		track = Bytes.byte(b, at.track_at).to_u64()
		genre_number = Bytes.byte(b, at.genre_at).to_u64()
		genre = if (genre_number == Id3.no_genre) "" else Names.genre(genre_number) ?? ""
		plain = |id, offset, value| { id, offset, size: 0, flags: [], warnings: [], encoding: Missing, body: Field(Model.plain(value)) }
		frames =
			[Id3.v1_frame("title", at.title.at, title), Id3.v1_frame("artist", at.artist.at, artist), Id3.v1_frame("album", at.album.at, album), Id3.v1_frame("year", at.year.at, year), Id3.v1_frame("comment", at.comment.at, comment)]
				.concat(if (v11) [plain("track", at.track_at, track.to_str())] else [])
				.append(plain("genre", at.genre_at, if (genre_number == Id3.no_genre) "" else "${genre_number.to_str()} ${if (genre == "") "Unknown" else genre}"))
		{
			kind: Id3v1({ track: v11 }),
			size: b.len(),
			flags: [],
			warnings: if (b.len() < at.size) ["ID3v1 tag is ${b.len().to_str()} bytes, not ${at.size.to_str()}"] else [],
			frames,
			clean: {
				..Model.empty_clean,
				title: Id3.v1_field(title),
				artist: Id3.v1_field(artist),
				album: Id3.v1_field(album),
				date: Model.date_from(Model.text(year.text)),
				comment: Id3.v1_field(comment),
				track: if (v11) Model.position_of(Known(track), Missing) else Missing,
				genres: if (genre == "") [] else [genre],
			},
		}
	}

	## Enhanced TAG holds the next 60 bytes of title, artist and album after the
	## ID3v1 tag's 30, plus a free-text genre, a speed and start and end times.
	read_enhanced : List(U8) -> Model.Tag
	read_enhanced = |b| {
		at = Id3.enhanced_layout
		title = Id3.v1_text(b, at.title)
		artist = Id3.v1_text(b, at.artist)
		album = Id3.v1_text(b, at.album)
		speed = match Bytes.byte(b, at.speed_at) {
			1 => "slow"
			2 => "medium"
			3 => "fast"
			4 => "hardcore"
			_ => ""
		}
		genre = Id3.v1_text(b, at.genre)
		start = Id3.v1_text(b, at.start)
		end = Id3.v1_text(b, at.end)
		plain = |id, offset, value| { id, offset, size: 0, flags: [], warnings: [], encoding: Missing, body: Field(Model.plain(value)) }
		{
			kind: EnhancedTag,
			size: b.len(),
			flags: [],
			warnings: if (b.len() < at.size) ["Enhanced TAG is ${b.len().to_str()} bytes, not ${at.size.to_str()}"] else [],
			frames: [
				Id3.v1_frame("title", at.title.at, title),
				Id3.v1_frame("artist", at.artist.at, artist),
				Id3.v1_frame("album", at.album.at, album),
				plain("speed", at.speed_at, speed),
				Id3.v1_frame("genre", at.genre.at, genre),
				Id3.v1_frame("start", at.start.at, start),
				Id3.v1_frame("end", at.end.at, end),
			],
			clean: {
				..Model.empty_clean,
				title: Id3.v1_field(title),
				artist: Id3.v1_field(artist),
				album: Id3.v1_field(album),
				genres: if (genre.text == "") [] else [genre.text],
			},
		}
	}

	## Text from a fixed field, cut at the first NUL, trailing spaces dropped.
	## The format says Latin-1; text a tagger wrote as UTF-8 or Windows-1252 is
	## repaired as in ID3v2. A field cut at its fixed width can end partway
	## through a UTF-8 character, which would make the rest look like
	## Windows-1252, so a cut-off character at the end is dropped first.
	v1_text : List(U8), Span -> Model.TextValue
	v1_text = |b, { at, len }| {
		field = b.sublist({ start: at, len }).keep_until(|x| x == 0)
		# Only a field that fills its width can have been cut.
		whole = if (field.len() == len) Id3.whole_utf8(field) else field
		checked = Id3.decode_checked(whole, 0, 3)
		bytes = Id3.without_trailing_spaces(field)
		stored = Bytes.latin1(bytes)
		{
			text: checked.text.trim_end(),
			repair: match (checked.repair, whole.len() < field.len()) {
				(Known(r), _) => Known({ stored, bytes, how: r.how })
				(Missing, True) => Known({ stored, bytes, how: Utf8AsLatin1 })
				(Missing, False) => Missing
			},
		}
	}

	## The bytes without a UTF-8 character cut off at the end, when that is
	## all that keeps them from being valid UTF-8; otherwise the bytes as they are.
	whole_utf8 : List(U8) -> List(U8)
	whole_utf8 = |b| {
		if Str.from_utf8(b).is_ok() return b
		# A cut-off character is a lead byte followed only by continuation bytes,
		# fewer than the lead byte announces. Those bytes are also Latin-1
		# letters and signs (à is 0xE0, "é»" is E9 BB), so they count only when
		# the rest already holds UTF-8 beyond ASCII.
		cut = |k| {
			tail = b.take_last(k)
			needed = Bytes.utf8_len(tail.first() ?? 0)
			k < needed and tail.drop_first(1).all(Bytes.is_continuation) and !b.drop_last(k).all(Bytes.is_ascii)
		}
		match [1, 2, 3].find_first(|k| k <= b.len() and cut(k)) {
			Ok(k) if Str.from_utf8(b.drop_last(k)).is_ok() => b.drop_last(k)
			_ => b
		}
	}

	## The bytes without trailing spaces. Trimming the decoded text instead would
	## also take U+0085, which is how Latin-1 reads a Windows-1252 ellipsis.
	without_trailing_spaces : List(U8) -> List(U8)
	without_trailing_spaces = |b| match b.find_last_index(|x| x != ' ') {
		Ok(last) => b.take_first(last + 1)
		Err(_) => []
	}

	## A frame for one fixed text field at `offset`, with its repair. The
	## format says Latin-1.
	v1_frame : Str, U64, Model.TextValue -> Model.Frame
	v1_frame = |id, offset, t| { id, offset, size: 0, flags: [], warnings: [], encoding: Known(Latin1), body: Field(t) }

	## The clean value of one fixed text field: missing when empty, fixed when
	## repaired.
	v1_field : Model.TextValue -> Model.Field(Str)
	v1_field = |t| match (Model.text(t.text), t.repair) {
		(Known(value), Known(r)) => Fixed({ value, raw: r.stored, how: r.how })
		(f, _) => f
	}

	# The clean record

	clean_v2 : List(Model.Frame) -> Model.Clean
	clean_v2 = |frames| {
		text = |ids| Id3.first_text(frames, ids)
		track = Model.position(text(["TRCK", "TRK"]))
		disc = Model.position(text(["TPOS", "TPA"]))
		date = Model.date_from(Id3.date_of(frames))
		has_grp1 = frames.any(|f| f.id == "GRP1")
		rating = Id3.first_rating(frames)
		{
			title: Id3.first_field(frames, ["TIT2", "TT2"]),
			artist: Id3.first_field(frames, ["TPE1", "TP1"]),
			album: Id3.first_field(frames, ["TALB", "TAL"]),
			album_artist: Id3.first_field(frames, ["TPE2", "TP2"]),
			track,
			disc,
			date,
			genres: Id3.genres_of(frames),
			comment: Id3.comment_of(frames),
			bpm: Model.tempo_from(text(["TBPM", "TBP"])),
			key: Model.key_from(text(["TKEY", "TKE"])),
			energy: Model.energy_from(Id3.user_text(frames, "energylevel")),
			dj_data: Model.texts_if([
				(frames.any(|f| match f.body { Owned({ owner, .. }) => owner == "TRAKTOR4", Traktor(_) => True, _ => False }), "Traktor"),
				(frames.any(|f| match f.body { Object({ desc, .. }) => desc.starts_with("Serato"), _ => False }), "Serato"),
			]),
			traktor: Model.opt(frames.keep_oks(Id3.traktor_of).first()),
			compilation: Model.flag(text(["TCMP", "TCP"])),
			rating: match rating {
				Known(r) if r > 0 => Known(Popm(r))
				_ => Missing
			},
			composer: Id3.first_field(frames, ["TCOM", "TCM"]),
			# iTunes 12.5 moved the grouping to GRP1 and gave TIT1 to the work, so
			# TIT1 is the work only in a tag that has GRP1.
			grouping: if (has_grp1) Id3.first_field(frames, ["GRP1"]) else Id3.first_field(frames, ["TIT1", "TT1"]),
			work: if (has_grp1) Id3.first_field(frames, ["TIT1", "TT1"]) else Missing,
			movement_name: Id3.first_field(frames, ["MVNM"]),
			movement: Model.position(text(["MVIN"])),
			pictures: frames.keep_oks(Model.picture_of).len(),
			lyrics: frames.any(|f| match f.body {
				Lyrics(n) => n.text.text.trim() != ""
				TooBig(_) => f.id == "USLT" or f.id == "ULT"
				_ => False
			}),
		}
	}

	## A frame's Traktor analysis, when it holds one.
	traktor_of : Model.Frame -> Try(Model.TraktorAnalysis, [NotTraktor])
	traktor_of = |f| match f.body {
		Traktor({ analysis, .. }) => Ok(analysis)
		_ => Err(NotTraktor)
	}

	## The first non-empty text frame among `ids` as a field: Fixed when
	## reading it took a repair, TooBig when it is too big to read.
	first_field : List(Model.Frame), List(Str) -> Model.Field(Str)
	first_field = |frames, ids| {
		found = frames.keep_if(|f| ids.contains(f.id)).find_first(|f| Id3.source_of(f).map_ok(|s| s != Known("")) ?? False)
		match found {
			Ok({ body: TooBig({ size, .. }), .. }) => TooBig(size)
			Ok(f) => {
				values = Id3.values_of(f) ?? []
				value = Model.joined(Model.texts_of(values))
				match Model.repairs(values).first() {
					Ok(repair) => Fixed({ value, raw: repair.stored, how: repair.how })
					Err(_) => Known(value)
				}
			}
			Err(_) => Missing
		}
	}

	## The values of the first text frame among `ids` that has text, joined,
	## or the size of that frame when it is too big to read.
	first_text : List(Model.Frame), List(Str) -> Model.Source
	first_text = |frames, ids|
		frames.keep_if(|f| ids.contains(f.id)).keep_oks(Id3.source_of).find_first(|s| s != Known("")) ?? Missing

	## A text frame's values joined, or its size when it is too big to read.
	source_of : Model.Frame -> Try(Model.Source, [NotText])
	source_of = |f| match f.body {
		Text(values) => Ok(Known(Model.joined(Model.texts_of(values))))
		TooBig({ size, .. }) => Ok(TooBig(size))
		_ => Err(NotText)
	}

	## The first value of the user text frame (TXXX) with this description,
	## compared without regard to ASCII case.
	user_text : List(Model.Frame), Str -> Model.Opt(Str)
	user_text = |frames, desc|
		Model.opt(
			frames
				.keep_oks(|f| match f.body {
					UserText({ desc: d, values }) if d.with_ascii_lowercased() == desc => Ok(Model.joined(Model.texts_of(values)))
					_ => Err(NotIt)
				})
				.find_first(|v| v != ""),
		)

	## A text frame's values.
	values_of : Model.Frame -> Try(List(Model.TextValue), [NotText])
	values_of = |f| match f.body {
		Text(values) => Ok(values)
		_ => Err(NotText)
	}

	## A text frame's values, as text.
	text_of : Model.Frame -> Try(List(Str), [NotText])
	text_of = |f| Id3.values_of(f).map_ok(Model.texts_of)

	## TDRC in ID3v2.4; TYER with TDAT (DDMM) in ID3v2.3 and 2.2.
	## TDAT and TIME only refine a year, so one too big to read is left out.
	date_of : List(Model.Frame) -> Model.Source
	date_of = |frames| match Id3.first_text(frames, ["TDRC"]) {
		Missing => match Id3.first_text(frames, ["TYER", "TYE"]) {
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
			year_source => year_source
		}
		found => found
	}

	## True when `s` is exactly `n` ASCII digits.
	digits : Str, U64 -> Bool
	digits = |s, n| {
		b = s.to_utf8()
		b.len() == n and b.all(Bytes.is_digit)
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
		match (text, $refs) {
			("", _) => $refs
			(_, []) => [Id3.genre_ref(text)]
			_ => $refs.append(text)
		}
	}

	genre_ref : Str -> Str
	genre_ref = |s| match s {
		"RX" => "Remix"
		"CR" => "Cover"
		_ =>
			match U64.from_str(s) {
				Ok(n) => Names.genre(n) ?? s
				Err(_) => s
			}
	}

	## The comment with no description, or else the first one that isn't an
	## iTunes data comment such as iTunNORM or iTunSMPB.
	## It is fixed when its text was repaired. A comment too big to read has
	## no description to choose by, so it counts only when no other comment
	## does.
	comment_of : List(Model.Frame) -> Model.Field(Str)
	comment_of = |frames| {
		notes = frames.keep_oks(Id3.comment_note).keep_if(|n| n.text != "")
		picked = match notes.find_first(|n| n.desc == "") {
			Ok(plain) => Ok(plain)
			Err(_) => notes.find_first(|n| !n.desc.starts_with("iTun"))
		}
		big_comment = frames.keep_oks(
			|f| match f.body {
				TooBig({ size, .. }) if f.id == "COMM" or f.id == "COM" => Ok(size)
				_ => Err(NotComment)
			},
		).first()
		match (picked, big_comment) {
			(Ok({ text, repair: Known(r), .. }), _) => Fixed({ value: text, raw: r.stored, how: r.how })
			(Ok({ text, .. }), _) => Known(text)
			(_, Ok(size)) => TooBig(size)
			_ => Missing
		}
	}

	## A comment frame's description, trimmed text and the text's repair.
	comment_note : Model.Frame -> Try({ desc : Str, text : Str, repair : Model.Opt(Model.Repair) }, [NotComment])
	comment_note = |f| match f.body {
		Comment({ desc, text, .. }) => Ok({ desc, text: text.text.trim(), repair: text.repair })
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

	## The width of the terminator, and of a code unit, in text of encoding
	## `enc`: 2 for UTF-16, with a byte order mark (1) or big-endian (2).
	term_width : U8 -> U64
	term_width = |enc| if (enc == 1 or enc == 2) 2 else 1

	## The values of a text frame: one per terminator-separated string, with
	## an empty trailing value from a final terminator dropped.
	text_values : List(U8), U8 -> List(Str)
	## In UTF-16 with a byte order mark, values after the first may leave the
	## mark out; they take the first value's byte order.
	text_values = |d, enc| {
		values = Id3.terms(d, Id3.term_width(enc))
		first = values.first() ?? []
		values.map_with_index(|v, i| Id3.decode(v, if (i == 0) enc else Id3.later_encoding(first, v, enc)))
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
		width = Id3.term_width(enc)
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
		b = if (Id3.term_width(enc) == 2 and bytes.len() % 2 == 1) bytes.drop_last(1) else bytes
		match enc {
			0 => Bytes.latin1(b)
			1 =>
				match Str.from_utf16_bom_lossy(b) {
					Ok(s) => s
					Err(_) => Str.from_utf16_le_lossy(b)
				}
			2 => Str.from_utf16_be_lossy(b)
			_ => Str.from_utf8_lossy(b)
		}
	}

	## The most bytes `peek` shows as text.
	peek_chars : U64
	peek_chars = 32

	## Printable ASCII as text, anything else in hex.
	peek : List(U8) -> Str
	peek = |d| {
		head = d.take_first(Id3.peek_chars)
		if !d.is_empty() and head.all(Bytes.is_printable) {
			text = Str.from_utf8_lossy(head)
			if (d.len() > Id3.peek_chars) "${text}..." else text
		} else {
			Bytes.hex(d)
		}
	}

	# Bytes

	## Four bytes of seven bits each, top bits ignored.
	syncsafe : List(U8), U64 -> U64
	syncsafe = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 128 + U8.bitwise_and(Bytes.byte(b, i + k), 0x7F).to_u64())

	## Where each of the ascending positions in resynchronized bytes sits in
	## the stored bytes they came from: past every 0x00 that resync dropped
	## before it. A position past the stored bytes keeps its distance past
	## their end.
	stored_positions : List(U8), List(U64) -> List(U64)
	stored_positions = |stored, positions| {
		var $raw = 0
		var $out = 0
		var $places = []
		for p in positions {
			while $out < p and $raw < stored.len() {
				if !Id3.dropped(stored, $raw) {
					$out = $out + 1
				}
				$raw = $raw + 1
			}
			# A 0x00 dropped right here comes before the byte at the position.
			while $raw < stored.len() and Id3.dropped(stored, $raw) {
				$raw = $raw + 1
			}
			$places = $places.append($raw + Bytes.sat_sub(p, $out))
		}
		$places
	}

	## True when resync drops the byte at `i`: a 0x00 right after a 0xFF.
	dropped : List(U8), U64 -> Bool
	dropped = |b, i| i > 0 and Bytes.byte(b, i) == 0 and Bytes.byte(b, i - 1) == Bytes.sync_byte

	## Undoes unsynchronization: every 0xFF 0x00 pair loses its 0x00.
	resync : List(U8) -> List(U8)
	resync = |b| {
		# A dropped byte is 0x00, never 0xFF, so looking back at the input
		# byte is the same as looking back at the output: FF 00 00 keeps one 00.
		b.fold_with_index(List.with_capacity(b.len()), |out, x, i| if (Id3.dropped(b, i)) out else out.append(x))
	}

	## Frame IDs are capital letters and digits.
	valid_id : List(U8) -> Bool
	valid_id = |id| !id.is_empty() and id.all(|x| Bytes.is_upper(x) or Bytes.is_digit(x))

	flag_set : U8, U8 -> Bool
	flag_set = |flags, bit| U8.bitwise_and(flags, bit) != 0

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
		and (t.frames.get(9) ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Encrypted }).body == Picture({ mime: "image/png", kind: 3, desc: "front", size: 4, data: [1, 2, 3, 4], after: Missing })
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
	txxx = (t.frames.get(3) ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Encrypted })
	t.kind == Id3v2({ major: 4, revision: 0 })
		and t.clean.artist == Known("One; Two")
		and Model.date_text(t.clean) == Known("2001-02-03")
		and Model.clean_year(t.clean) == Known(2001)
		and t.clean.genres == ["Pop", "Synth"]
		and txxx.flags == ["unsynchronized", "data-length"]
		and txxx.body == UserText({ desc: "a\u(ff)\u(e0)", values: [] })
}

# ID3v2.2: 3-character IDs, 24-bit sizes, PIC.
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
	f = (t.frames.get(0) ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Encrypted })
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
# ID3v2.3 TYER, TDAT and TIME make one date.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TYER", [0].concat("2001".to_utf8())).concat(frame("TDAT", [0].concat("0302".to_utf8()))).concat(frame("TIME", [0].concat("1430".to_utf8())))
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	Model.date_text(t.clean) == Known("2001-02-03T14:30")
}

# A repaired field is in the clean record, and `fixed` names the repair.

# Latin-1 text holding Windows-1252 quotes is repaired, and says so.
expect Id3.decode_checked([0x93, 0x48, 0x69, 0x94], 0, 3) == { text: "\u(201C)Hi\u(201D)", repair: Known({ stored: "\u(93)Hi\u(94)", bytes: [0x93, 0x48, 0x69, 0x94], how: Windows1252AsLatin1 }) }

# Latin-1 text that is valid UTF-8 is read as UTF-8.
expect Id3.decode_checked("caf\u(e9)".to_utf8(), 0, 3) == { text: "caf\u(e9)", repair: Known({ stored: "caf\u(c3)\u(a9)", bytes: [0x63, 0x61, 0x66, 0xC3, 0xA9], how: Utf8AsLatin1 }) }

# UTF-8 encoded twice is undone.
expect Id3.decode_checked("caf\u(c3)\u(a9)".to_utf8(), 3, 4) == { text: "caf\u(e9)", repair: Known({ stored: "caf\u(c3)\u(a9)", bytes: [0x63, 0x61, 0x66, 0xC3, 0x83, 0xC2, 0xA9], how: DoubleEncodedUtf8 }) }

# Plain ASCII and correctly declared text need no repair.
expect Id3.decode_checked("Plain".to_utf8(), 0, 3).repair == Missing and Id3.decode_checked("caf\u(e9)".to_utf8(), 3, 4).repair == Missing

# A repaired title is Fixed in the clean record, with the declared reading.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TIT2", [0, 0x93, 0x48, 0x69, 0x94])
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	t.clean.title == Fixed({ value: "\u(201C)Hi\u(201D)", raw: "\u(93)Hi\u(94)", how: Windows1252AsLatin1 })
}

# Each value of a text frame carries its own repair: the declared reading, the
# stored bytes and the fix. A value that needed none carries no repair.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TPE1", [0].concat("Plain".to_utf8()).concat([0, 0x53, 0x75, 0xC3, 0xB8]))
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	match t.frames.first() {
		Ok(f) => f.body == Text([Model.plain("Plain"), { text: "Su\u(f8)", repair: Known({ stored: "Su\u(c3)\u(b8)", bytes: [0x53, 0x75, 0xC3, 0xB8], how: Utf8AsLatin1 }) }])
		Err(_) => False
	}
}

# An ID3v1 field's repair keeps the field's bytes, trailing spaces dropped.
expect {
	title = [0x4D, 0x6F, 0x69, 0x85, 0x20]
	t = Id3.read("TAG".to_utf8().concat(title).concat(List.repeat(0, 25 + 30 + 30 + 4 + 30)).append(255))
	match t.frames.first() {
		Ok(f) => f.body == Field({ text: "Moi\u(2026)", repair: Known({ stored: "Moi\u(85)", bytes: [0x4D, 0x6F, 0x69, 0x85], how: Windows1252AsLatin1 }) })
		Err(_) => False
	}
}

# Text, comment and lyrics frames carry the encoding their first byte
# declares; other frames, and a byte that names no encoding, carry none.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames =
		frame("TIT2", [0].concat("a".to_utf8()))
			.concat(frame("TPE1", [1, 0xFF, 0xFE, 0x61, 0]))
			.concat(frame("TALB", [2, 0, 0x61]))
			.concat(frame("TCON", [3].concat("a".to_utf8())))
			.concat(frame("TXXX", [3].concat("d".to_utf8()).concat([0]).concat("a".to_utf8())))
			.concat(frame("TCOM", [7].concat("a".to_utf8())))
			.concat(frame("COMM", [0].concat("eng".to_utf8()).concat([0]).concat("a".to_utf8())))
			.concat(frame("WOAR", "http://example.org".to_utf8()))
	t = Id3.read([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	t.frames.map(|f| f.encoding) == [Known(Latin1), Known(Utf16), Known(Utf16Be), Known(Utf8), Known(Utf8), Missing, Known(Latin1), Missing]
}

# ID3v1 and Enhanced TAG text fields are Latin-1; the track, genre and speed,
# stored as numbers, carry no encoding.
expect {
	v1 = Id3.read("TAG".to_utf8().concat(List.repeat(0, 30 + 30 + 30 + 4 + 28)).concat([0, 7, 17]))
	enhanced = Id3.read("TAG+".to_utf8().concat(List.repeat(0, 223)))
	v1.frames.map(|f| (f.id, f.encoding)) == [("title", Known(Latin1)), ("artist", Known(Latin1)), ("album", Known(Latin1)), ("year", Known(Latin1)), ("comment", Known(Latin1)), ("track", Missing), ("genre", Missing)]
		and enhanced.frames.map(|f| f.encoding) == [Known(Latin1), Known(Latin1), Known(Latin1), Missing, Known(Latin1), Known(Latin1), Known(Latin1)]
}

# With GRP1 (iTunes 12.5 and later) TIT1 is the work; without it, the grouping.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	tag = |frames| [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	new = Id3.read(tag(frame("TIT1", [0].concat("Tabula Rasa".to_utf8())).concat(frame("GRP1", [0].concat("Minimalism".to_utf8()))).concat(frame("MVNM", [0].concat("Ludus".to_utf8()))).concat(frame("MVIN", [0].concat("1/2".to_utf8())))))
	old = Id3.read(tag(frame("TIT1", [0].concat("Late Night".to_utf8()))))
	new.clean.work == Known("Tabula Rasa")
		and new.clean.grouping == Known("Minimalism")
		and new.clean.movement_name == Known("Ludus")
		and Model.number_of(new.clean.movement) == Known(1)
		and Model.total_of(new.clean.movement) == Known(2)
		and old.clean.grouping == Known("Late Night")
		and old.clean.work == Missing
}

# ID3v1 text a tagger wrote as UTF-8 or Windows-1252 is repaired, the raw kept.
expect {
	pad = |bytes, n| bytes.concat(List.repeat(0, Bytes.sat_sub(n, bytes.len()))).take_first(n)
	v1 = |title, artist| "TAG".to_utf8().concat(pad(title, 30)).concat(pad(artist, 30)).concat(List.repeat(0, 30 + 4 + 30)).append(255)
	t = Id3.read(v1("Dub".to_utf8(), "Sundf\u(f8)r".to_utf8()))
	t.clean.artist == Fixed({ value: "Sundf\u(f8)r", raw: "Sundf\u(c3)\u(b8)r", how: Utf8AsLatin1 })
		and t.clean.title == Known("Dub")
}

# A UTF-8 character cut off at the field's width is dropped, not read as
# Windows-1252, and the field counts as repaired: a whole ’ (E2 80 99) then
# the first byte of a two-byte character, or then the first two bytes of a
# three-byte character.
expect {
	v1 = |title| Id3.read("TAG".to_utf8().concat(title).concat(List.repeat(0, 30 + 30 + 4 + 30)).append(255))
	whole_then_cut = v1(List.repeat('a', 26).concat([0xE2, 0x80, 0x99, 0xC3]))
	whole_then_two = v1(List.repeat('a', 25).concat([0xE2, 0x80, 0x99, 0xE2, 0x80]))
	value_of = |f| match f {
		Fixed({ how: Utf8AsLatin1, value, .. }) => value
		_ => "not repaired as UTF-8"
	}
	value_of(whole_then_cut.clean.title) == Str.concat(Str.repeat("a", 26), "\u(2019)")
		and value_of(whole_then_two.clean.title) == Str.concat(Str.repeat("a", 25), "\u(2019)")
}

# A full field whose only high bytes look like the start of a cut UTF-8
# character is Latin-1 as stored: "é»" is E9 BB, a three-byte lead and a
# continuation byte.
expect {
	v1 = |title| Id3.read("TAG".to_utf8().concat(title).concat(List.repeat(0, 30 + 30 + 4 + 30)).append(255))
	v1(List.repeat('A', 28).concat([0xE9, 0xBB])).clean.title == Known(Str.concat(Str.repeat("A", 28), "\u(e9)\u(bb)"))
}

# A Windows-1252 ellipsis in ID3v1.
expect {
	title = "Moi".to_utf8().append(0x85)
	t = Id3.read("TAG".to_utf8().concat(title).concat(List.repeat(0, 26 + 30 + 30 + 4 + 30)).append(255))
	t.clean.title == Fixed({ value: "Moi\u(2026)", raw: "Moi\u(85)", how: Windows1252AsLatin1 })
}

# Plain Latin-1 text keeps every character: "F\u(ea)te" ends in bytes that
# aren't a cut-off UTF-8 character, a short "l\u(e0)" can't have been cut, and
# a full field ending in "\u(e0)" with no UTF-8 before it is Latin-1.
expect {
	v1 = |title| Id3.read("TAG".to_utf8().concat(title).concat(List.repeat(0, 30 + 30 + 4 + 30)).append(255))
	pad = |bytes| bytes.concat(List.repeat(0, 30 - bytes.len()))
	v1(pad([0x46, 0xEA, 0x74, 0x65])).clean.title == Known("F\u(ea)te")
		and v1(pad([0x6C, 0xE0])).clean.title == Known("l\u(e0)")
		and v1(List.repeat('a', 29).append(0xE0)).clean.title == Known(Str.concat(Str.repeat("a", 29), "\u(e0)"))
}

# A compressed frame keeps its zlib bytes and declared size for the consumer,
# with no warning: compression is valid ID3, only not decoded here.
expect {
	zlib = [0x78, 0x9C, 1, 2, 3]
	body = [0, 0, 0, 9].concat(zlib)
	frame = "TIT2".to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0x80]).concat(body)
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frame.len().to_u8_wrap()].concat(frame))
	match t.frames.first() {
		Ok(f) => f.warnings == [] and f.body == Compressed({ decompressed: Known(9), data: zlib })
		Err(_) => False
	}
}

# A comment's text is repaired like a text frame's: UTF-8 in a frame that
# declares Latin-1 reads as UTF-8, the frame keeps the repair, and the clean
# comment is fixed.
expect {
	body = [0].concat("eng".to_utf8()).concat([0]).concat("Caf\u(e9)".to_utf8())
	frame = "COMM".to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frame.len().to_u8_wrap()].concat(frame))
	t.clean.comment == Fixed({ value: "Caf\u(e9)", raw: "Caf\u(c3)\u(a9)", how: Utf8AsLatin1 })
		and (t.frames.first() ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Encrypted }).encoding == Known(Latin1)
}

# In UTF-16 with a byte order mark, values after the first that leave the
# mark out take the first value's byte order and need no repair, after a
# little-endian or a big-endian mark alike; a later value with its own mark
# is read by it. Only a first value without a mark is repaired.
expect {
	frame = |body| "TPE1".to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	values = |body| match Id3.read([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, (body.len() + 10).to_u8_wrap()].concat(frame(body))).frames.first() {
		Ok(f) => f.body
		Err(_) => Encrypted
	}
	values([1, 0xFF, 0xFE, 0x41, 0, 0, 0, 0x42, 0]) == Text([Model.plain("A"), Model.plain("B")])
		and values([1, 0xFE, 0xFF, 0, 0x41, 0, 0, 0, 0x42]) == Text([Model.plain("A"), Model.plain("B")])
		and values([1, 0xFE, 0xFF, 0, 0x41, 0, 0, 0xFF, 0xFE, 0x42, 0]) == Text([Model.plain("A"), Model.plain("B")])
		and values([1, 0x41, 0, 0, 0, 0x42, 0]) == Text([{ text: "A", repair: Known({ stored: "A", bytes: [0x41, 0], how: Utf16WithoutBom }) }, Model.plain("B")])
}
expect Id3.text_values([0xFE, 0xFF, 0, 0x41, 0, 0, 0xFF, 0xFE, 0x42, 0], 1) == ["A", "B"]

# Each frame's offset is where its data starts in the region: past the
# header, the extended header and the frame headers before it. In a tag
# unsynchronized as a whole, it is past the 0x00 bytes resync dropped too.
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TIT2", [0, 0x61]).concat(frame("TPE1", [0, 0x62]))
	plain = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	ext = [0, 0, 0, 6, 0, 0, 0, 0, 0, 0].concat(frames)
	extended = Id3.read([0x49, 0x44, 0x33, 3, 0, 0x40, 0, 0, 0, ext.len().to_u8_wrap()].concat(ext))
	# FF 00 E0 is FF E0 resynchronized: one byte of TIT2's data is dropped.
	unsynced = frame("TIT2", [0, 0xFF, 0xE0]).concat(frame("TPE1", [0, 0x62]))
	stored = unsynced.sublist({ start: 0, len: 12 }).concat([0x00]).concat(unsynced.drop_first(12))
	whole = Id3.read([0x49, 0x44, 0x33, 3, 0, 0x80, 0, 0, 0, stored.len().to_u8_wrap()].concat(stored))
	plain.frames.map(|f| f.offset) == [20, 32]
		and extended.frames.map(|f| f.offset) == [30, 42]
		and whole.frames.map(|f| f.offset) == [20, 34]
		and whole.frames.map(|f| f.body) == [Text([Model.plain("\u(ff)\u(e0)")]), Text([Model.plain("b")])]
}

expect Id3.stored_positions([0xFF, 0, 0xE0, 0xFF, 0, 0, 1], [0, 2, 3, 4, 9]) == [0, 3, 5, 6, 11]

# ID3v1 fields sit at fixed offsets.
expect Id3.read("TAG".to_utf8().concat(List.repeat(0, 30 + 30 + 30 + 4 + 28)).concat([0, 7, 17])).frames.map(|f| f.offset) == [3, 33, 63, 93, 97, 126, 127]

# A frame of text over Model.max_text bytes is not decoded: its body says it
# is too big, with its size and how it is stored, it keeps its declared
# encoding, and the clean field it would give is TooBig. One of exactly
# Model.max_text bytes is read, and a picture of any size is not affected.
expect {
	ss = |n| [(n // 2097152) % 128, (n // 16384) % 128, (n // 128) % 128, n % 128].map(|x| x.to_u8_wrap())
	be32 = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())
	f3 = |id, body| id.to_utf8().concat(be32(body.len())).concat([0, 0]).concat(body)
	f4 = |id, flags, body| id.to_utf8().concat(ss(body.len())).concat([0, flags]).concat(body)
	tag = |major, flags, frames| [0x49, 0x44, 0x33, major, 0, flags].concat(ss(frames.len())).concat(frames)
	big = List.repeat('a', Model.max_text)
	n = Model.max_text + 1
	v23 = Id3.read(
		tag(3, 0, f3("TIT2", [1].concat(big))
			.concat(f3("TALB", [0].concat(List.repeat('a', Model.max_text - 1))))
			.concat(f3("TRCK", [0].concat(big)))
			.concat(f3("COMM", [0].concat("eng".to_utf8()).concat(big)))
			.concat(f3("USLT", [0].concat("eng".to_utf8()).concat(big)))
			.concat(f3("WOAR", big.append('a')))
			.concat(f3("APIC", [0].concat("image/png".to_utf8()).concat([0, 3, 0]).concat(big)))),
	)
	v24 = Id3.read(tag(4, 0, f4("TIT2", 0x02, [3].concat(big))))
	whole = Id3.read(tag(3, 0x80, f3("TPE1", [0].concat(big))))
	v23.frames.map(|f| (f.body, f.encoding)).take_first(6)
	== [
		(TooBig({ size: n, unsync: NotUnsynchronized }), Known(Utf16)),
		(Text([Model.plain(Str.repeat("a", Model.max_text - 1))]), Known(Latin1)),
		(TooBig({ size: n, unsync: NotUnsynchronized }), Known(Latin1)),
		(TooBig({ size: n + 3, unsync: NotUnsynchronized }), Known(Latin1)),
		(TooBig({ size: n + 3, unsync: NotUnsynchronized }), Known(Latin1)),
		(TooBig({ size: n, unsync: NotUnsynchronized }), Missing),
	]
		and v23.clean.pictures == 1
		and v23.clean.title == TooBig(n)
		and v23.clean.track == TooBig(n)
		and v23.clean.comment == TooBig(n + 3)
		and v23.clean.lyrics
		and v24.frames.map(|f| f.body) == [TooBig({ size: n, unsync: FrameUnsynchronized })]
		and whole.frames.map(|f| f.body) == [TooBig({ size: n, unsync: TagUnsynchronized })]
		and whole.clean.artist == TooBig(n)
}

# A comment too big to read gives way to one that can be read.
expect {
	be32 = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())
	f3 = |id, body| id.to_utf8().concat(be32(body.len())).concat([0, 0]).concat(body)
	frames = f3("COMM", [0].concat("eng".to_utf8()).concat(List.repeat('a', Model.max_text))).concat(f3("COMM", [0].concat("eng".to_utf8()).concat("x".to_utf8()).concat([0]).concat("note".to_utf8())))
	size = frames.len()
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, (size // 2097152).to_u8_wrap(), ((size // 16384) % 128).to_u8_wrap(), ((size // 128) % 128).to_u8_wrap(), (size % 128).to_u8_wrap()].concat(frames))
	t.clean.comment == Known("note")
}

# In a tag unsynchronized as a whole, a frame too big to read gives the size
# it takes as stored: every 0xFF there is followed by a 0x00 the reader of
# the file meets and resync drops.
expect {
	text = [0].concat(List.repeat(0xFF, Model.max_text + 2))
	stored = text.join_map(|x| if (x == 0xFF) [0xFF, 0] else [x])
	size = text.len()
	frame = "TIT2".to_utf8().concat([(size // 16777216).to_u8_wrap(), ((size // 65536) % 256).to_u8_wrap(), ((size // 256) % 256).to_u8_wrap(), (size % 256).to_u8_wrap(), 0, 0]).concat(stored)
	n = frame.len()
	header = [0x49, 0x44, 0x33, 3, 0, 0x80, ((n // 2097152) % 128).to_u8_wrap(), ((n // 16384) % 128).to_u8_wrap(), ((n // 128) % 128).to_u8_wrap(), (n % 128).to_u8_wrap()]
	t = Id3.read(header.concat(frame))
	match t.frames.first() {
		Ok({ body: TooBig({ size: stored_size, unsync: TagUnsynchronized }), offset, .. }) => stored_size == stored.len() and offset == 20
		_ => False
	}
}

# A picture frame that runs past its image's end holds what's there: the
# byte count and the frames an earlier tag left behind.
expect {
	png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0].concat("IEND".to_utf8()).concat([1, 2, 3, 4])
	old = "TIT2".to_utf8().concat([0, 0, 0, 3, 0, 0, 0, 0x41, 0x42]).concat("TBPM".to_utf8()).concat([0, 0, 0, 4, 0, 0, 0, 0x31, 0x32, 0x30])
	body = [0].concat("image/png".to_utf8()).concat([0, 3, 0]).concat(png).concat(old)
	frame = "APIC".to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	t = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, frame.len().to_u8_wrap()].concat(frame))
	clean = "APIC".to_utf8().concat([0, 0, 0, (body.len() - old.len()).to_u8_wrap(), 0, 0]).concat(body.take_first(body.len() - old.len()))
	plain = Id3.read([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, clean.len().to_u8_wrap()].concat(clean))
	match (t.frames.first(), plain.frames.first()) {
		(Ok({ body: Picture(p), .. }), Ok({ body: Picture(q), .. })) => p.after == Known({ size: old.len(), frames: ["TIT2", "TBPM"] }) and q.after == Missing
		_ => False
	}
}

# Buried frames are found past zero bytes, and a frame cut off by the end of
# the picture frame still counts.
expect {
	cut = [0].concat("PRIV".to_utf8()).concat([0, 0, 0x10, 0, 0, 0]).concat("TRAKTOR4".to_utf8()).concat([0, 1, 2])
	Id3.frame_ids(cut, 3) == ["PRIV"] and Id3.frame_ids([0, 0, 0], 3) == []
}
