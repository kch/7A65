## Reads one APEv1 or APEv2 tag region into a tag with the same shape as
## `Id3.read` gives.
##
## The region is a whole tag as the host found it: the optional 32-byte
## header, the items, and the footer (absent only when the header says so).
## Sizes are little-endian, and every read is bounds-checked. APEv2 text is
## UTF-8 with NUL between multiple values. APEv1 names no encoding.
##
## A binary item is an "unknown" frame flagged "binary", with its size and a
## short preview. An external locator is a "url" frame flagged "external".

import JsonOut

Ape :: [].{

	read = |bytes| {
		n = bytes.len()
		has_header = Ape.magic_at(bytes, 0) and Ape.flag(Ape.le32(bytes, 20), 29)
		has_footer = n >= (if (has_header) 64 else 32) and Ape.magic_at(bytes, n - 32) and !Ape.flag(Ape.le32(bytes, n - 12), 29)
		at = if (has_footer) n - 32 else 0
		number = Ape.le32(bytes, at + 8)
		declared = Ape.le32(bytes, at + 12)
		count = Ape.le32(bytes, at + 16)
		tag_flags = Ape.le32(bytes, at + 20)
		start = if (has_header) 32 else 0
		end = if (has_footer) n - 32 else n
		walked = Ape.read_items(bytes.sublist({ start, len: Ape.sat_sub(end, start) }), count, number)
		var $flags = []
		if has_header {
			$flags = $flags.append("header")
		} else {}
		if has_footer {
			$flags = $flags.append("footer")
		} else {}
		if Ape.flag(tag_flags, 0) {
			$flags = $flags.append("read-only")
		} else {}
		var $warnings = []
		if n < 32 or !Ape.magic_at(bytes, at) {
			$warnings = $warnings.append("region is shorter than an APE header")
		} else if number != 1000 and number != 2000 {
			$warnings = $warnings.append("unknown APE version ${number.to_str()}, read as version 2")
		} else {}
		expected = Ape.sat_sub(end, start) + (if (has_footer) 32 else 0)
		if n >= 32 and declared != expected {
			$warnings = $warnings.append("tag says ${declared.to_str()} bytes, region holds ${expected.to_str()}")
		} else {}
		{
			kind: Ape({ version: if (number == 1000) 1 else 2 }),
			size: n,
			flags: $flags,
			warnings: $warnings.concat(walked.warnings),
			frames: walked.frames,
			clean: Ape.clean(walked.items),
		}
	}

	## The items in `d`, as frames, and as key and values for the clean record.
	read_items = |d, count, number| {
		n = d.len()
		var $pos = 0
		var $seen = 0
		var $frames = []
		var $items = []
		var $warnings = []
		var $done = False
		while !$done and $seen < count and $pos + 8 < n {
			size = Ape.le32(d, $pos)
			item_flags = Ape.le32(d, $pos + 4)
			key_start = $pos + 8
			# Keys are at most 255 bytes and end in a NUL.
			window = d.sublist({ start: key_start, len: 256 })
			key_len = window.keep_until(|x| x == 0).len()
			if key_len == window.len() {
				$warnings = $warnings.append("item key at byte ${$pos.to_str()} has no end, rest of tag skipped")
				$done = True
			} else {
				key_bytes = window.take_first(key_len)
				key = Ape.latin1(key_bytes)
				data_start = key_start + key_len + 1
				room = Ape.sat_sub(n, data_start)
				data = d.sublist({ start: data_start, len: U64.min(size, room) })
				# APEv1 has no item types: every item is text.
				kind = if (number == 1000) 0 else (item_flags // 2) % 4
				var $flags = []
				if number != 1000 and Ape.flag(item_flags, 0) {
					$flags = $flags.append("read-only")
				} else {}
				var $notes = []
				if key_len == 0 or !key_bytes.all(|x| x >= 0x20 and x < 0x7F) {
					$notes = $notes.append("item key is not printable ASCII")
				} else {}
				if size > room {
					$notes = $notes.append("item says ${size.to_str()} bytes, ${room.to_str()} left in tag")
				} else {}
				utf8 = Str.from_utf8(data).is_ok()
				if (kind == 0 or kind == 2) and !utf8 and number != 1000 {
					$notes = $notes.append("not valid UTF-8, read as Latin-1")
				} else {}
				if kind == 3 {
					$notes = $notes.append("reserved item type, shown as binary")
				} else {}
				if kind == 0 {
					values = Ape.split_values(data)
					$frames = $frames.append({ id: key, size, flags: $flags, warnings: $notes, body: Text(values) })
					$items = $items.append({ key: Ape.lower(key_bytes), values })
				} else if kind == 2 {
					url = Ape.text(data)
					$frames = $frames.append({ id: key, size, flags: $flags.append("external"), warnings: $notes, body: Url(url) })
				} else {
					$frames = $frames.append({ id: key, size, flags: $flags.append("binary"), warnings: $notes, body: Unknown({ preview: Ape.preview(data) }) })
					$items = $items.append({ key: Ape.lower(key_bytes), values: [] })
				}
				$seen = $seen + 1
				$pos = data_start + size
			}
		}
		if !$done and $seen < count {
			$warnings = $warnings.append("tag says ${count.to_str()} items, ${$seen.to_str()} read")
		} else {}
		{ frames: $frames, items: $items, warnings: $warnings }
	}

	clean = |items| {
		first = |keys| Ape.first_value(items, keys)
		track = Ape.position(first(["track"]))
		disc = Ape.position(first(["disc", "discnumber"]))
		date = first(["year"])
		var $genres = []
		for item in items {
			if item.key == "genre" {
				for v in item.values {
					name = v.trim()
					if name != "" and !$genres.contains(name) {
						$genres = $genres.append(name)
					} else {}
				}
			} else {}
		}
		{
			title: first(["title"]),
			artist: first(["artist"]),
			album: first(["album"]),
			album_artist: first(["album artist", "albumartist"]),
			track,
			disc,
			date,
			genres: $genres,
			comment: first(["comment"]),
			bpm: first(["bpm"]),
			key: Missing,
			compilation: Missing,
			rating: Missing,
			composer: first(["composer"]),
			grouping: Missing,
			pictures: items.keep_if(|i| i.key.starts_with("cover art")).len(),
			lyrics: first(["lyrics"]) != Missing,
		}
	}

	## The values of the first item among `keys` that has text, joined.
	first_value = |items, keys| {
		var $found = Missing
		for item in items {
			if $found == Missing and keys.contains(item.key) {
				joined = Str.join_with(item.values.map(Str.trim).keep_if(|v| v != ""), "; ")
				if joined != "" {
					$found = Known(joined)
				} else {}
			} else {}
		}
		$found
	}

	## "3/12" as number 3 of 12. Either half may be missing.
	position = |value| match value {
		Missing => { number: Missing, total: Missing }
		Known(s) => {
			(a, b) = match s.split_first("/") {
				Ok({ before, after }) => (before, after)
				Err(_) => (s, "")
			}
			{ number: Ape.known_num(a), total: Ape.known_num(b) }
		}
	}

	known_num = |s| match U64.from_str(s.trim()) {
		Ok(n) => Known(n)
		Err(_) => Missing
	}

	year_of = |date| {
		head = date.to_utf8().take_first(4)
		if (head.len() == 4) Ape.known_num(Str.from_utf8_lossy(head)) else Missing
	}

	## NUL-separated values, with the empty one after a final NUL dropped.
	split_values : List(U8) -> List(Str)
	split_values = |d| {
		var $out = []
		var $current = []
		for b in d {
			if b == 0 {
				$out = $out.append(Ape.text($current))
				$current = []
			} else {
				$current = $current.append(b)
			}
		}
		if $current.is_empty() $out else $out.append(Ape.text($current))
	}

	## UTF-8, or Latin-1 when the bytes are not valid UTF-8.
	text : List(U8) -> Str
	text = |b| match Str.from_utf8(b) {
		Ok(s) => s
		Err(_) => Ape.latin1(b)
	}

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

	## Keys compare without regard to ASCII case.
	lower : List(U8) -> Str
	lower = |b| Ape.latin1(b.map(|x| if (x >= 0x41 and x <= 0x5A) x + 32 else x))

	## The first 16 bytes in hex.
	preview : List(U8) -> Str
	preview = |d| {
		hex = Str.join_with(d.take_first(16).map(JsonOut.hex_byte), " ")
		if (d.len() > 16) "${hex} ..." else hex
	}

	magic_at : List(U8), U64 -> Bool
	magic_at = |b, i| b.sublist({ start: i, len: 8 }) == "APETAGEX".to_utf8()

	le32 : List(U8), U64 -> U64
	le32 = |b, i| [3, 2, 1, 0].fold(0, |acc, k| acc * 256 + (b.get(i + k) ?? 0).to_u64())

	## True when bit number `bit` of `word` is set.
	flag : U64, U8 -> Bool
	flag = |word, bit| U64.bitwise_and(U64.shr_zf_wrap(word, bit), 1) == 1

	sat_sub : U64, U64 -> U64
	sat_sub = |a, b| if (a > b) a - b else 0
}

# Tests. Fixtures are built here from synthetic text.

# APEv2 with header and footer: text, multiple values, "n/total", a binary
# item, an external locator and a ReplayGain item.
expect {
	le = |v| [v % 256, (v // 256) % 256, (v // 65536) % 256, v // 16777216].map(|x| x.to_u8_wrap())
	item = |key, flags, value| le(value.len()).concat(le(flags)).concat(key.to_utf8()).concat([0]).concat(value)
	items =
		item("Title", 0, "Sample Title".to_utf8())
			.concat(item("ARTIST", 1, "One".to_utf8().concat([0]).concat("Two".to_utf8())))
			.concat(item("Track", 0, "3/12".to_utf8()))
			.concat(item("Year", 0, "1999".to_utf8()))
			.concat(item("Genre", 0, "Ambient".to_utf8()))
			.concat(item("Cover Art (Front)", 2, "a.png".to_utf8().concat([0, 1, 2])))
			.concat(item("Related", 4, "http://example.org".to_utf8()))
			.concat(item("replaygain_track_gain", 0, "-6.00 dB".to_utf8()))
	head = |flags| "APETAGEX".to_utf8().concat(le(2000)).concat(le(items.len() + 32)).concat(le(8)).concat(le(flags)).concat(List.repeat(0, 8))
	t = Ape.read(head(0xA0000000).concat(items).concat(head(0x80000000)))
	c = t.clean
	t.kind == Ape({ version: 2 })
		and t.flags == ["header", "footer"]
		and t.warnings == []
		and t.frames.len() == 8
		and c.title == Known("Sample Title")
		and c.artist == Known("One; Two")
		and c.track.number == Known(3)
		and c.track.total == Known(12)
		and c.date == Known("1999")
		and c.genres == ["Ambient"]
		and c.pictures == 1
		and t.frames.map(|f| f.flags).get(5) == Ok(["binary"])
		and t.frames.map(|f| f.flags).get(6) == Ok(["external"])
		and t.frames.map(|f| f.id).get(7) == Ok("replaygain_track_gain")
}

# APEv1: footer only, Latin-1 text with a final NUL.
expect {
	le = |v| [v % 256, (v // 256) % 256, 0, 0].map(|x| x.to_u8_wrap())
	items = le(5).concat(le(0)).concat("Title".to_utf8()).concat([0, 0x63, 0x61, 0x66, 0xE9, 0])
	foot = "APETAGEX".to_utf8().concat(le(1000)).concat(le(items.len() + 32)).concat(le(1)).concat(List.repeat(0, 12))
	t = Ape.read(items.concat(foot))
	t.kind == Ape({ version: 1 }) and t.warnings == [] and t.frames.map(|f| f.warnings) == [[]] and t.clean.title == Known("caf\u(e9)")
}

# A header with no footer, and an item larger than the tag.
expect {
	le = |v| [v % 256, (v // 256) % 256, (v // 65536) % 256, v // 16777216].map(|x| x.to_u8_wrap())
	items = le(4000000000).concat(le(0)).concat("Title".to_utf8()).concat([0]).concat("Cut".to_utf8())
	head = "APETAGEX".to_utf8().concat(le(2000)).concat(le(items.len())).concat(le(9)).concat(le(0xE0000000)).concat(List.repeat(0, 8))
	t = Ape.read(head.concat(items))
	t.flags == ["header"] and t.clean.title == Known("Cut") and t.warnings == ["tag says 9 items, 1 read"] and t.frames.map(|f| f.warnings.len()) == [1]
}

expect Ape.read("APETAGEX".to_utf8()).frames.len() == 0
expect Ape.read("APETAGEX".to_utf8().concat(List.repeat(0xFF, 24))).frames.len() == 0
