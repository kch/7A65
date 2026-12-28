## Reads a FLAC metadata section into the same tag shape the ID3 reader makes.
##
## A region runs from the "fLaC" magic through the last metadata block; the
## audio frames are never part of it. Nothing here trusts a length field:
## every read is bounds-checked, and damage becomes a warning.
##
## Frames are one per Vorbis comment, named by its key as stored, and one per
## metadata block, named by the block type.

Flac :: [].{

	read = |bytes| {
		n = bytes.len()
		var $pos = 4
		var $frames = []
		var $warnings = []
		var $comments = []
		var $comment_blocks = 0
		var $streaminfos = 0
		var $blocks = 0
		var $pictures = 0
		var $done = False
		while !$done and $pos + 4 <= n {
			head = Flac.byte(bytes, $pos)
			kind = U8.bitwise_and(head, 0x7F)
			last = head >= 0x80
			len = Flac.be24(bytes, $pos + 1)
			start = $pos + 4
			room = Flac.sat_sub(n, start)
			data = bytes.sublist({ start, len: U64.min(len, room) })
			if kind == 127 {
				$warnings = $warnings.append("invalid block type 127 at byte ${$pos.to_str()}, rest of metadata skipped")
				$done = True
			} else {
				if $blocks == 0 and kind != 0 {
					$warnings = $warnings.append("the first metadata block is not STREAMINFO")
				} else {}
				$blocks = $blocks + 1
				short = if (len > room) ["block says ${len.to_str()} bytes, ${room.to_str()} left in the metadata"] else []
				if len > room {
					$warnings = $warnings.append("metadata runs past the end of the region")
				} else {}
				name = Flac.block_name(kind)
				if kind == 4 {
					block = Flac.read_comments(data)
					$comment_blocks = $comment_blocks + 1
					$frames = $frames.append({ id: name, size: len, flags: [], warnings: short.concat(block.warnings), body: Text([block.vendor]) })
					for c in block.comments {
						$frames = $frames.append(c.frame)
					}
					if $comment_blocks == 1 {
						$comments = block.comments
					} else {
						$warnings = $warnings.append("more than one VORBIS_COMMENT block, the summary uses the first")
					}
				} else if kind == 6 {
					pic = Flac.read_picture(data)
					$pictures = $pictures + 1
					$frames = $frames.append({ id: name, size: len, flags: [], warnings: short.concat(pic.warnings), body: pic.body })
				} else if kind == 0 {
					$streaminfos = $streaminfos + 1
					info = Flac.read_streaminfo(data)
					$frames = $frames.append({ id: name, size: len, flags: [], warnings: short.concat(info.warnings), body: info.body })
				} else {
					preview =
						if (kind == 1)
							"padding"
						else if (kind == 2)
							Flac.peek(data.take_first(4))
						else
							""
					$frames = $frames.append({ id: name, size: len, flags: [], warnings: short, body: Unknown({ preview: preview }) })
				}
				$pos = start + len
				$done = last
			}
		}
		if !$done {
			$warnings = $warnings.append("metadata ends without a last block")
		} else {}
		if $streaminfos != 1 {
			$warnings = $warnings.append("${$streaminfos.to_str()} STREAMINFO blocks, there should be one")
		} else {}
		{
			kind: Flac,
			size: n,
			flags: [],
			warnings: $warnings.concat(Flac.repeats($comments)),
			frames: $frames,
			clean: Flac.clean($comments, $pictures),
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
		if d.len() < 34 {
			{ warnings: ["STREAMINFO is ${d.len().to_str()} bytes, not 34"], body: Unknown({ preview: "" }) }
		} else {
			b10 = Flac.byte(d, 10).to_u64()
			b11 = Flac.byte(d, 11).to_u64()
			b12 = Flac.byte(d, 12).to_u64()
			b13 = Flac.byte(d, 13).to_u64()
			rate = b10 * 4096 + b11 * 16 + b12 // 16
			channels = (b12 // 2) % 8 + 1
			bits = (b12 % 2) * 16 + b13 // 16 + 1
			frames = (b13 % 16) * 4294967296 + Flac.be32(d, 14)
			{
				warnings: [],
				body: Text([
					"sample_rate=${rate.to_str()}",
					"channels=${channels.to_str()}",
					"bits=${bits.to_str()}",
					"frames=${frames.to_str()}",
				]),
			}
		}
	}

	## The vendor string and the comments of a VORBIS_COMMENT block. Lengths
	## are 32-bit little-endian. Each comment comes with its frame and, for
	## the summary, its key in capitals.
	read_comments = |d| {
		n = d.len()
		var $warnings = []
		var $comments = []
		vendor_len = Flac.le32(d, 0)
		vendor = Flac.utf8(d.sublist({ start: 4, len: vendor_len }))
		if !vendor.ok {
			$warnings = $warnings.append("vendor string is not valid UTF-8")
		} else {}
		var $pos = 4 + vendor_len
		if $pos + 4 > n {
			{ vendor: vendor.text, comments: [], warnings: $warnings.append("malformed comment block") }
		} else {
			count = Flac.le32(d, $pos)
			$pos = $pos + 4
			var $i = 0
			while $i < count and $pos + 4 <= n {
				len = Flac.le32(d, $pos)
				start = $pos + 4
				room = Flac.sat_sub(n, start)
				raw = d.sublist({ start, len: U64.min(len, room) })
				cut = if (len > room) ["comment says ${len.to_str()} bytes, ${room.to_str()} left in the block"] else []
				$comments = $comments.append(Flac.read_comment(raw, len, cut))
				$pos = start + len
				$i = $i + 1
			}
			if $i < count or $pos > n {
				$warnings = $warnings.append("malformed comment block: ${count.to_str()} comments declared, ${$i.to_str()} read")
			} else {}
			{ vendor: vendor.text, comments: $comments, warnings: $warnings }
		}
	}

	## One "KEY=value" comment. Pictures some writers put in comments as
	## base64 are reported by size, not repeated in the output.
	read_comment = |raw, len, cut| {
		split = match raw.split_first(0x3D) {
			Ok({ before, after }) => { key: before, value: after, warnings: [] }
			Err(_) => { key: [], value: raw, warnings: ["comment without \"=\""] }
		}
		key = Flac.utf8(split.key)
		value = Flac.utf8(split.value)
		upper = key.text.with_ascii_uppercased()
		bad = if (key.ok and value.ok) [] else ["invalid UTF-8"]
		picture = upper == "COVERART" or upper == "METADATA_BLOCK_PICTURE"
		body =
			if (picture)
				Unknown({ preview: "base64 picture, not decoded" })
			else
				Text([value.text])
		{
			key: upper,
			value: if (picture) "" else value.text.trim(),
			frame: { id: key.text, size: len, flags: [], warnings: cut.concat(split.warnings).concat(bad), body },
		}
	}

	## A PICTURE block: type, MIME, description, dimensions, then the image.
	## All lengths are 32-bit big-endian.
	read_picture = |d| {
		n = d.len()
		kind = Flac.be32(d, 0)
		mime_len = Flac.be32(d, 4)
		mime = Flac.utf8(d.sublist({ start: 8, len: mime_len }))
		desc_at = 8 + mime_len
		desc_len = Flac.be32(d, desc_at)
		desc = Flac.utf8(d.sublist({ start: desc_at + 4, len: desc_len }))
		# Width, height, depth and color count sit between description and data.
		len_at = desc_at + 4 + desc_len + 16
		size = Flac.be32(d, len_at)
		data = d.sublist({ start: len_at + 4, len: size })
		var $warnings = []
		if len_at + 4 > n {
			$warnings = $warnings.append("PICTURE block is cut short")
		} else if data.len() < size {
			$warnings = $warnings.append("picture says ${size.to_str()} bytes, ${data.len().to_str()} left in the block")
		} else {}
		if !(mime.ok and desc.ok) {
			$warnings = $warnings.append("invalid UTF-8")
		} else {}
		if kind > 255 {
			$warnings = $warnings.append("picture type ${kind.to_str()} is out of range")
		} else {}
		{
			warnings: $warnings,
			body: Picture({ mime: mime.text, kind: U64.min(kind, 255).to_u8_wrap(), desc: desc.text, size: data.len(), data }),
		}
	}

	## One warning for each key that appears more than once, in file order.
	repeats = |comments| {
		var $counts = Dict.empty()
		var $keys = []
		for c in comments {
			if c.key != "" {
				seen = $counts.get(c.key) ?? 0.U64
				if seen == 1 {
					$keys = $keys.append(c.key)
				} else {}
				$counts = $counts.insert(c.key, seen + 1)
			} else {}
		}
		$keys.map(|k| "key ${k} appears ${($counts.get(k) ?? 0).to_str()} times")
	}

	# The clean record

	clean = |comments, pictures| {
		text = |keys| Flac.joined(comments, keys)
		track = Flac.position(Flac.first(comments, ["TRACKNUMBER"]))
		disc = Flac.position(Flac.first(comments, ["DISCNUMBER"]))
		date = Flac.first(comments, ["DATE", "YEAR"])
		# RATING has no fixed scale: up to 5 reads as stars, up to 100 as a percentage.
		rating = match Flac.number(Flac.first(comments, ["RATING"])) {
			Known(r) if r <= 5 => Known(Stars(r.to_u8_wrap()))
			Known(r) if r <= 100 => Known(Percent(r.to_u8_wrap()))
			_ => Missing
		}
		{
			title: text(["TITLE"]),
			artist: text(["ARTIST"]),
			album: text(["ALBUM"]),
			album_artist: text(["ALBUMARTIST", "ALBUM ARTIST", "ALBUM_ARTIST"]),
			track: { number: track.number, total: Flac.or_number(Flac.first(comments, ["TRACKTOTAL", "TOTALTRACKS"]), track.total) },
			disc: { number: disc.number, total: Flac.or_number(Flac.first(comments, ["DISCTOTAL", "TOTALDISCS"]), disc.total) },
			date,
			genres: Flac.values(comments, "GENRE"),
			comment: match Flac.first(comments, ["COMMENT"]) {
				Known(v) => Known(v)
				Missing => Flac.first(comments, ["DESCRIPTION"])
			},
			bpm: Flac.first(comments, ["BPM"]),
			key: Flac.first(comments, ["KEY", "INITIALKEY"]),
			compilation: match Flac.first(comments, ["COMPILATION"]) {
				Known(v) => if (v == "1") Known(True) else if (v == "0") Known(False) else Missing
				Missing => Missing
			},
			rating,
			composer: text(["COMPOSER"]),
			grouping: text(["GROUPING", "CONTENTGROUP"]),
			pictures,
			lyrics: !Flac.values(comments, "LYRICS").is_empty() or !Flac.values(comments, "UNSYNCEDLYRICS").is_empty(),
		}
	}

	## The distinct non-empty values of one key, in file order.
	values = |comments, key| {
		var $out = []
		for c in comments {
			if c.key == key and c.value != "" and !$out.contains(c.value) {
				$out = $out.append(c.value)
			} else {}
		}
		$out
	}

	## All values of the first of `keys` that has any, joined.
	joined = |comments, keys| {
		var $found = []
		for k in keys {
			if $found.is_empty() {
				$found = Flac.values(comments, k)
			} else {}
		}
		if ($found.is_empty()) Missing else Known(Str.join_with($found, "; "))
	}

	## The first value of the first of `keys` that has any.
	first = |comments, keys| {
		var $found = Missing
		for k in keys {
			if $found == Missing {
				match Flac.values(comments, k).first() {
					Ok(v) => {
						$found = Known(v)
					}
					Err(_) => {}
				}
			} else {}
		}
		$found
	}

	number = |text| match text {
		Known(s) => match U64.from_str(s.trim()) {
			Ok(x) => Known(x)
			Err(_) => Missing
		}
		Missing => Missing
	}

	or_number = |text, fallback| match Flac.number(text) {
		Known(x) => Known(x)
		Missing => fallback
	}

	## "3/12" as 3 of 12; a plain "3" has no total.
	position = |text| match text {
		Missing => { number: Missing, total: Missing }
		Known(s) => match s.split_first("/") {
			Ok({ before, after }) => { number: Flac.number(Known(before)), total: Flac.number(Known(after)) }
			Err(_) => { number: Flac.number(Known(s)), total: Missing }
		}
	}

	year_of = |date| {
		head = date.to_utf8().take_first(4)
		if (head.len() == 4) Flac.number(Known(Str.from_utf8_lossy(head))) else Missing
	}


	# Bytes

	## Text from bytes, with whether they were valid UTF-8; invalid bytes
	## read as replacement characters.
	utf8 = |b| match Str.from_utf8(b) {
		Ok(text) => { text, ok: True }
		Err(_) => { text: Str.from_utf8_lossy(b), ok: False }
	}

	## Printable ASCII as text, else nothing: an APPLICATION block's ID.
	peek = |d|
		if (d.all(|x| x >= 0x20 and x < 0x7F)) Str.from_utf8_lossy(d) else ""

	byte : List(U8), U64 -> U8
	byte = |b, i| b.get(i) ?? 0

	be24 : List(U8), U64 -> U64
	be24 = |b, i| [0, 1, 2].fold(0, |acc, k| acc * 256 + Flac.byte(b, i + k).to_u64())

	be32 : List(U8), U64 -> U64
	be32 = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 256 + Flac.byte(b, i + k).to_u64())

	le32 : List(U8), U64 -> U64
	le32 = |b, i| [3, 2, 1, 0].fold(0, |acc, k| acc * 256 + Flac.byte(b, i + k).to_u64())

	sat_sub : U64, U64 -> U64
	sat_sub = |a, b| if (a > b) a - b else 0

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
		var $out = Flac.sample_le32(6).concat("vendor".to_utf8()).concat(Flac.sample_le32(list.len()))
		for c in list {
			$out = $out.concat(entry(c))
		}
		$out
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
	t.warnings == ["key ARTIST appears 2 times", "key GENRE appears 2 times", "key COMMENT appears 2 times"]
		and t.frames.len() == 19
		and c.title == Known("Sample Title")
		and c.artist == Known("One; Two")
		and c.album_artist == Known("Various")
		and c.track.number == Known(3)
		and c.track.total == Known(12)
		and c.disc.number == Known(1)
		and c.disc.total == Known(2)
		and c.date == Known("1999-12-24")
		and c.genres == ["Alpha", "Beta"]
		and c.comment == Known("first")
		and c.compilation == Known(True)
		and c.rating == Known(Percent(80))
		and c.pictures == 1
		and c.lyrics
}

expect {
	t = Flac.read("fLaC".to_utf8().concat(Flac.sample_block(0, True, Flac.sample_streaminfo)))
	match t.frames.first() {
		Ok(f) => f.body == Text(["sample_rate=44100", "channels=2", "bits=16", "frames=1000000"]) and t.warnings == []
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
