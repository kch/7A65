## Reads a FLAC metadata section into the same tag shape the ID3 reader makes.
##
## A region runs from the "fLaC" magic through the last metadata block; the
## audio frames are never part of it. Nothing here trusts a length field:
## every read is bounds-checked, and damage becomes a warning.
##
## Frames are one per Vorbis comment, named by its key as stored, and one per
## metadata block, named by the block type.

import Bytes
import Model

Flac :: [].{

	read = |bytes| {
		walked = Flac.read_blocks(bytes)
		blocks = walked.blocks
		first_comments = blocks.find_first_index(|b| b.kind == 4)
		comments = blocks.find_first(|b| b.kind == 4).map_ok(|b| Flac.read_comments(b.data, b.start).comments) ?? []
		block_warnings = blocks.map_with_index(
			|b, i| Model.texts_if([
				(i == 0 and b.kind != 0, "the first metadata block is not STREAMINFO"),
				(b.len > b.room, "metadata runs past the end of the region"),
				(b.kind == 4 and first_comments != Ok(i), "more than one VORBIS_COMMENT block, the summary uses the first"),
			]),
		)
		end_warning = match walked.end {
			Last => []
			Invalid(pos) => ["invalid block type 127 at byte ${pos.to_str()}, rest of metadata skipped"]
			Unended => ["metadata ends without a last block"]
		}
		streaminfos = blocks.count_if(|b| b.kind == 0)
		info_warning = Model.texts_if([(streaminfos != 1, "${streaminfos.to_str()} STREAMINFO blocks, there should be one")])
		{
			kind: Flac,
			size: bytes.len(),
			flags: [],
			warnings: block_warnings.join().concat(end_warning).concat(info_warning).concat(Model.repeats(comments.map(|c| c.key).keep_if(|k| k != ""), "key")),
			frames: blocks.join_map(Flac.block_frames),
			clean: Flac.clean(comments, blocks.count_if(|b| b.kind == 6)),
		}
	}

	## The metadata blocks after the magic, and how they end: at the last
	## block, at a block of the invalid type 127, or at the end of the region.
	read_blocks : List(U8) -> { blocks : List(Block), end : [Last, Invalid(U64), Unended] }
	read_blocks = |bytes| {
		n = bytes.len()
		var $pos = 4
		var $out = []
		while $pos + 4 <= n {
			head = Bytes.byte(bytes, $pos)
			kind = U8.bitwise_and(head, 0x7F)
			if kind == 127 return { blocks: $out, end: Invalid($pos) }
			len = Bytes.be24(bytes, $pos + 1)
			start = $pos + 4
			room = Bytes.sat_sub(n, start)
			$out = $out.append({ kind, start, len, room, data: bytes.sublist({ start, len: U64.min(len, room) }) })
			if head >= 0x80 return { blocks: $out, end: Last }
			$pos = start + len
		}
		{ blocks: $out, end: Unended }
	}

	## The frames for one block: the block itself, then for VORBIS_COMMENT
	## one per comment.
	block_frames : Block -> List(Model.Frame)
	block_frames = |b| {
		short = Model.texts_if([(b.len > b.room, "block says ${b.len.to_str()} bytes, ${b.room.to_str()} left in the metadata")])
		frame = |warnings, body| { id: Flac.block_name(b.kind), offset: b.start, size: b.len, flags: [], warnings: short.concat(warnings), encoding: Missing, body }
		match b.kind {
			0 => {
				info = Flac.read_streaminfo(b.data)
				[frame(info.warnings, info.body)]
			}
			1 => [frame([], Unknown({ preview: "padding" }))]
			2 => [frame([], Unknown({ preview: Flac.peek(b.data.take_first(4)) }))]
			4 => {
				block = Flac.read_comments(b.data, b.start)
				[{ ..frame(block.warnings, Text([Model.plain(block.vendor)])), encoding: Known(Utf8) }].concat(block.comments.map(|c| c.frame))
			}
			6 => {
				pic = Flac.read_picture(b.data)
				[frame(pic.warnings, pic.body)]
			}
			_ => [frame([], Unknown({ preview: "" }))]
		}
	}

	block_name : U8 -> Str
	block_name = |kind| match kind {
		0 => "STREAMINFO"
		1 => "PADDING"
		2 => "APPLICATION"
		3 => "SEEKTABLE"
		4 => "VORBIS_COMMENT"
		5 => "CUESHEET"
		6 => "PICTURE"
		_ => "BLOCK ${kind.to_str()}"
	}

	## Sample rate, channels, bits per sample and total samples per channel
	## (frames), packed from byte 10 as 20, 3, 5 and 36 bits.
	read_streaminfo = |d| {
		if d.len() < 34 return { warnings: ["STREAMINFO is ${d.len().to_str()} bytes, not 34"], body: Unknown({ preview: "" }) }
		b10 = Bytes.byte(d, 10).to_u64()
		b11 = Bytes.byte(d, 11).to_u64()
		b12 = Bytes.byte(d, 12).to_u64()
		b13 = Bytes.byte(d, 13).to_u64()
		rate = b10 * 4096 + b11 * 16 + b12 // 16
		channels = (b12 // 2) % 8 + 1
		bits = (b12 % 2) * 16 + b13 // 16 + 1
		frames = (b13 % 16) * 4294967296 + Bytes.be32(d, 14)
		{
			warnings: [],
			body: Text([
				"sample_rate=${rate.to_str()}",
				"channels=${channels.to_str()}",
				"bits=${bits.to_str()}",
				"frames=${frames.to_str()}",
			].map(Model.plain)),
		}
	}

	## The vendor string and the comments of a VORBIS_COMMENT block whose data
	## starts at `base` in the region. Lengths are 32-bit little-endian. Each
	## comment comes with its frame and, for the summary, its key in capitals.
	read_comments = |d, base| {
		n = d.len()
		vendor_len = Bytes.le32(d, 0)
		vendor = Bytes.utf8(d.sublist({ start: 4, len: vendor_len }))
		vendor_warning = Model.texts_if([(!vendor.ok, "vendor string is not valid UTF-8")])
		count_at = 4 + vendor_len
		if count_at + 4 > n return { vendor: vendor.text, comments: [], warnings: vendor_warning.append("malformed comment block") }
		count = Bytes.le32(d, count_at)
		var $pos = count_at + 4
		var $comments = []
		while $comments.len() < count and $pos + 4 <= n {
			len = Bytes.le32(d, $pos)
			start = $pos + 4
			room = Bytes.sat_sub(n, start)
			raw = d.sublist({ start, len: U64.min(len, room) })
			cut = Model.texts_if([(len > room, "comment says ${len.to_str()} bytes, ${room.to_str()} left in the block")])
			$comments = $comments.append(Flac.read_comment(raw, base + start, len, cut))
			$pos = start + len
		}
		short = Model.texts_if([($comments.len() < count or $pos > n, "malformed comment block: ${count.to_str()} comments declared, ${$comments.len().to_str()} read")])
		{ vendor: vendor.text, comments: $comments, warnings: vendor_warning.concat(short) }
	}

	## One "KEY=value" comment. Pictures some writers put in comments as
	## base64 are reported by size, not repeated in the output.
	read_comment = |raw, offset, len, cut| {
		split = match raw.split_first(0x3D) {
			Ok({ before, after }) => { key: before, value: after, warnings: [] }
			Err(_) => { key: [], value: raw, warnings: ["comment without \"=\""] }
		}
		key = Bytes.utf8(split.key)
		value = Bytes.utf8(split.value)
		upper = key.text.with_ascii_uppercased()
		bad = if (key.ok and value.ok) [] else ["invalid UTF-8"]
		picture = upper == "COVERART" or upper == "METADATA_BLOCK_PICTURE"
		(body, encoding) =
			if (picture)
				(Unknown({ preview: "base64 picture, not decoded" }), Missing)
			else
				(Text([Model.plain(value.text)]), Known(Utf8))
		{
			key: upper,
			value: if (picture) "" else value.text.trim(),
			frame: { id: key.text, offset, size: len, flags: [], warnings: cut.concat(split.warnings).concat(bad), encoding, body },
		}
	}

	## A PICTURE block: type, MIME, description, dimensions, then the image.
	## All lengths are 32-bit big-endian.
	read_picture = |d| {
		n = d.len()
		kind = Bytes.be32(d, 0)
		mime_len = Bytes.be32(d, 4)
		mime = Bytes.utf8(d.sublist({ start: 8, len: mime_len }))
		desc_at = 8 + mime_len
		desc_len = Bytes.be32(d, desc_at)
		desc = Bytes.utf8(d.sublist({ start: desc_at + 4, len: desc_len }))
		# Width, height, depth and color count sit between description and data.
		len_at = desc_at + 4 + desc_len + 16
		size = Bytes.be32(d, len_at)
		data = d.sublist({ start: len_at + 4, len: size })
		length_warning = match (len_at + 4 > n, data.len() < size) {
			(True, _) => ["PICTURE block is cut short"]
			(_, True) => ["picture says ${size.to_str()} bytes, ${data.len().to_str()} left in the block"]
			_ => []
		}
		other_warnings = Model.texts_if([
			(!(mime.ok and desc.ok), "invalid UTF-8"),
			(kind > 255, "picture type ${kind.to_str()} is out of range"),
		])
		{
			warnings: length_warning.concat(other_warnings),
			body: Picture({ mime: mime.text, kind: U64.min(kind, 4294967295).to_u32_wrap(), desc: desc.text, size: data.len(), data }),
		}
	}

	# The clean record

	clean = |comments, pictures| {
		text = |keys| Flac.joined(comments, keys)
		track = Model.position(Flac.first(comments, ["TRACKNUMBER"]))
		disc = Model.position(Flac.first(comments, ["DISCNUMBER"]))
		date = Model.date_from(Flac.first(comments, ["DATE", "YEAR"]))
		# RATING has no fixed scale: up to 5 reads as stars, up to 100 as a percentage.
		rating = match Flac.number(Flac.first(comments, ["RATING"])) {
			Known(r) if r <= 5 => match Model.StarCount.from(r.to_u8_wrap()) {
				Ok(stars) => Known(Stars(stars))
				Err(_) => Missing
			}
			Known(r) if r <= 100 => match Model.Percentage.from(r.to_u8_wrap()) {
				Ok(percent) => Known(Percent(percent))
				Err(_) => Missing
			}
			_ => Missing
		}
		{
			title: text(["TITLE"]),
			artist: text(["ARTIST"]),
			album: text(["ALBUM"]),
			album_artist: text(["ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST"]),
			track: Flac.with_total(track, Flac.first(comments, ["TRACKTOTAL", "TOTALTRACKS"])),
			disc: Flac.with_total(disc, Flac.first(comments, ["DISCTOTAL", "TOTALDISCS"])),
			date,
			genres: Flac.values(comments, "GENRE"),
			comment: match Flac.first(comments, ["COMMENT"]) {
				Known(v) => Known(v)
				Missing => Flac.first(comments, ["DESCRIPTION"])
			},
			bpm: Model.tempo_from(Flac.first(comments, ["BPM"])),
			key: Model.key_from(Flac.first(comments, ["KEY", "INITIALKEY"])),
			energy: Model.energy_from(Flac.first(comments, ["ENERGYLEVEL", "ENERGY"])),
			dj_data: Model.texts_if([(comments.any(|c| c.key.starts_with("SERATO_")), "Serato")]),
			traktor: Missing,
			compilation: Model.flag(Flac.first(comments, ["COMPILATION"])),
			rating,
			composer: text(["COMPOSER"]),
			grouping: text(["GROUPING", "CONTENTGROUP"]),
			work: text(["WORK"]),
			movement_name: text(["MOVEMENTNAME"]),
			movement: Flac.with_total(Model.position(Flac.first(comments, ["MOVEMENT"])), Flac.first(comments, ["MOVEMENTTOTAL"])),
			pictures,
			lyrics: !Flac.values(comments, "LYRICS").is_empty() or !Flac.values(comments, "UNSYNCEDLYRICS").is_empty(),
		}
	}

	## The distinct non-empty values of one key, in file order.
	## At most Model.max_values are kept, so checking for repeats stays cheap.
	values = |comments, key|
		Model.distinct(comments.keep_if(|c| c.key == key and c.value != "").map(|c| c.value))

	## All values of the first of `keys` that has any, joined.
	joined = |comments, keys|
		keys
			.map(|k| Flac.values(comments, k))
			.find_first(|vs| !vs.is_empty())
			.map_ok(|vs| Known(Str.join_with(vs, "; "))) ?? Missing

	## The first value of the first of `keys` that has any.
	first = |comments, keys| Model.opt(keys.keep_oks(|k| Flac.values(comments, k).first()).first())

	number = |text| match text {
		Known(s) => Model.number(s)
		Missing => Missing
	}

	## A position with its total taken from a separate key such as
	## TRACKTOTAL when that holds one; an invalid position stays invalid.
	with_total : Model.Field(Model.Position), Model.Opt(Str) -> Model.Field(Model.Position)
	with_total = |pos, total_text| {
		total = match total_text {
			Known(t) => match Model.part(t.trim()) {
				Ok(n) => n
				Err(_) => Missing
			}
			Missing => Missing
		}
		match (pos, total) {
			(Invalid(raw), _) => Invalid(raw)
			(_, Missing) => pos
			(_, Known(_)) => Model.position_of(Model.number_of(pos), total)
		}
	}

	# Bytes

	## Printable ASCII as text, else nothing: an APPLICATION block's ID.
	peek = |d|
		if (d.all(|x| x >= 0x20 and x < 0x7F)) Str.from_utf8_lossy(d) else ""

	# Fixtures for the tests, from synthetic text.

	sample_block = |kind, last, body| {
		n = body.len()
		[(if (last) kind + 128 else kind), (n // 65536).to_u8_wrap(), (n // 256).to_u8_wrap(), n.to_u8_wrap()].concat(body)
	}

	sample_le32 = |x| [x.to_u8_wrap(), (x // 256).to_u8_wrap(), (x // 65536).to_u8_wrap(), (x // 16777216).to_u8_wrap()]

	sample_be32 = |x| [(x // 16777216).to_u8_wrap(), (x // 65536).to_u8_wrap(), (x // 256).to_u8_wrap(), x.to_u8_wrap()]

	## 44100 Hz, 2 channels, 16 bits, 1000000 frames.
	sample_streaminfo = List.repeat(0, 10).concat([0x0A, 0xC4, 0x42, 0xF0, 0x00, 0x0F, 0x42, 0x40]).concat(List.repeat(0, 16))

	sample_comments = |list| {
		entry = |c| Flac.sample_le32(c.len()).concat(c)
		Flac.sample_le32(6).concat("vendor".to_utf8()).concat(Flac.sample_le32(list.len())).concat(list.join_map(entry))
	}

	sample_picture = |kind, data|
		Flac.sample_be32(kind)
			.concat(Flac.sample_be32(9))
			.concat("image/png".to_utf8())
			.concat(Flac.sample_be32(1))
			.concat("d".to_utf8())
			.concat(List.repeat(0, 16))
			.concat(Flac.sample_be32(data.len()))
			.concat(data)
}

## One metadata block as read: its type, where its data starts in the
## region, its declared length, the bytes left in the region after its header,
## and its data as far as it goes.
Block : { kind : U8, start : U64, len : U64, room : U64, data : List(U8) }

expect {
	comments = [
		"title=Sample Title",
		"ARTIST=One",
		"Artist=Two",
		"album artist=Various",
		"TRACKNUMBER=3/12",
		"DISCNUMBER=1",
		"TOTALDISCS=2",
		"DATE=1999-12-24",
		"GENRE=Alpha",
		"GENRE=Beta",
		"COMMENT=first",
		"COMMENT=second",
		"COMPILATION=1",
		"RATING=80",
		"LYRICS=la",
	].map(Str.to_utf8)
	region = "fLaC".to_utf8()
		.concat(Flac.sample_block(0, False, Flac.sample_streaminfo))
		.concat(Flac.sample_block(4, False, Flac.sample_comments(comments)))
		.concat(Flac.sample_block(6, False, Flac.sample_picture(3, [1, 2, 3])))
		.concat(Flac.sample_block(1, True, List.repeat(0, 8)))
	t = Flac.read(region)
	c = t.clean
	rated = match c.rating {
		Known(r) => (Model.stars(r), Model.rating_value(r))
		Missing => (0, 0)
	}
	t.warnings == ["key ARTIST appears 2 times", "key GENRE appears 2 times", "key COMMENT appears 2 times"]
		and t.frames.len() == 19
		and c.title == Known("Sample Title")
		and c.artist == Known("One; Two")
		and c.album_artist == Known("Various")
		and Model.number_of(c.track) == Known(3)
		and Model.total_of(c.track) == Known(12)
		and Model.number_of(c.disc) == Known(1)
		and Model.total_of(c.disc) == Known(2)
		and Model.date_text(c) == Known("1999-12-24")
		and c.genres == ["Alpha", "Beta"]
		and c.comment == Known("first")
		and c.compilation == Known(True)
		and rated == (4, 80)
		and c.pictures == 1
		and c.lyrics
		and t.frames.map(|f| (f.id, f.encoding)).take_first(3) == [("STREAMINFO", Missing), ("VORBIS_COMMENT", Known(Utf8)), ("title", Known(Utf8))]
		and t.frames.map(|f| (f.id, f.encoding)).take_last(2) == [("PICTURE", Missing), ("PADDING", Missing)]
}

expect {
	t = Flac.read("fLaC".to_utf8().concat(Flac.sample_block(0, True, Flac.sample_streaminfo)))
	match t.frames.first() {
		Ok(f) => f.body == Text(["sample_rate=44100", "channels=2", "bits=16", "frames=1000000"].map(Model.plain)) and t.warnings == []
		Err(_) => False
	}
}

# A comment without "=", invalid UTF-8, a second comment block, block type 127.
expect {
	region = "fLaC".to_utf8()
		.concat(Flac.sample_block(0, False, Flac.sample_streaminfo))
		.concat(Flac.sample_block(4, False, Flac.sample_comments(["noequals".to_utf8(), "TITLE=".to_utf8().concat([0xFF])])))
		.concat(Flac.sample_block(4, False, Flac.sample_comments(["TITLE=other".to_utf8()])))
		.concat([127, 0, 0, 0])
	t = Flac.read(region)
	flagged = t.frames.keep_if(|f| !f.warnings.is_empty())
	flagged.len() == 2 and t.warnings.len() == 2 and t.clean.title == Known("\u(fffd)")
}

# Lengths that run past the end, in a block, a comment and a picture.
expect {
	cut = Flac.read("fLaC".to_utf8().concat([4, 0, 1, 0]).concat(Flac.sample_le32(6)).concat("vendor".to_utf8()).concat(Flac.sample_le32(5)).concat(Flac.sample_le32(4000000000)))
	pic = Flac.read("fLaC".to_utf8().concat(Flac.sample_block(6, True, Flac.sample_be32(3).concat(Flac.sample_be32(4000000000)))))
	!cut.warnings.is_empty() and cut.frames.len() == 2 and !pic.warnings.is_empty() and pic.frames.len() == 1
}

expect Flac.read("fLaC".to_utf8()).frames == []
expect Flac.read("fLaC".to_utf8().concat(Flac.sample_block(4, True, [200, 0, 0, 0]))).frames.len() == 1
