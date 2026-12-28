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

import Bytes
import JsonOut
import Model

Ape :: [].{

	## The signature that starts an APE header and footer.
	magic : List(U8)
	magic = "APETAGEX".to_utf8()

	## The header and footer of an APE tag, one layout (APEv2 specification,
	## "APE Tags Header"): its size and where each number sits in it.
	block : { size : U64, version_at : U64, size_at : U64, count_at : U64, flags_at : U64 }
	block = { size: 32, version_at: 8, size_at: 12, count_at: 16, flags_at: 20 }

	## Bit numbers in the tag and item flags: the block is a header, and the
	## tag or item is read-only.
	is_header_bit : U8
	is_header_bit = 29

	read_only_bit : U8
	read_only_bit = 0

	## What an item holds, from bits 1 and 2 of its flags.
	ItemKind : [TextItem, BinaryItem, Locator, ReservedItem]

	item_kind : U64 -> ItemKind
	item_kind = |item_flags| match (item_flags // 2) % 4 {
		0 => TextItem
		1 => BinaryItem
		2 => Locator
		_ => ReservedItem
	}

	## The version a header's number names.
	version_of : U64 -> [V1, V2, Other(U64)]
	version_of = |number| match number {
		1000 => V1
		2000 => V2
		_ => Other(number)
	}

	## The length of an item's size and flags, before its key.
	item_header : U64
	item_header = 8

	## The longest key, in bytes.
	max_key : U64
	max_key = 255

	read = |bytes| {
		n = bytes.len()
		size = Ape.block.size
		flags_at = Ape.block.flags_at
		has_header = Ape.magic_at(bytes, 0) and Ape.flag(Bytes.le32(bytes, flags_at), Ape.is_header_bit)
		has_footer = n >= (if (has_header) 2 * size else size) and Ape.magic_at(bytes, n - size) and !Ape.flag(Bytes.le32(bytes, n - size + flags_at), Ape.is_header_bit)
		at = if (has_footer) n - size else 0
		number = Bytes.le32(bytes, at + Ape.block.version_at)
		version = Ape.version_of(number)
		declared = Bytes.le32(bytes, at + Ape.block.size_at)
		count = Bytes.le32(bytes, at + Ape.block.count_at)
		tag_flags = Bytes.le32(bytes, at + flags_at)
		start = if (has_header) size else 0
		end = if (has_footer) n - size else n
		walked = Ape.read_items(bytes.sublist({ start, len: Bytes.sat_sub(end, start) }), start, count, version)
		flags = Model.texts_if([(has_header, "header"), (has_footer, "footer"), (Ape.flag(tag_flags, Ape.read_only_bit), "read-only")])
		version_warning = match (n < size or !Ape.magic_at(bytes, at), version) {
			(True, _) => ["region is shorter than an APE header"]
			(_, V1) | (_, V2) => []
			_ => ["unknown APE version ${number.to_str()}, read as version 2"]
		}
		expected = Bytes.sat_sub(end, start) + (if (has_footer) size else 0)
		size_warning = Model.texts_if([(n >= size and declared != expected, "tag says ${declared.to_str()} bytes, region holds ${expected.to_str()}")])
		frames = walked.read.map(|r| r.frame)
		{
			kind: Ape(version),
			size: n,
			flags,
			warnings: version_warning.concat(size_warning).concat(walked.warnings),
			frames,
			clean: {
				..Ape.clean(walked.read.join_map(|r| r.keyed)),
				pictures: frames.count_if(|fr| match fr.body {
					Picture(_) => True
					_ => False
				}),
			},
		}
	}

	## The items in `d`, which starts at `base` in the region, each as a frame
	## and, unless it is a locator, as key and values for the clean record.
	read_items = |d, base, count, version| {
		var $pos = 0
		var $read = []
		while $read.len() < count and $pos + Ape.item_header < d.len() {
			match Ape.item_at(d, base, $pos, version) {
				Read(item, next) => {
					$read = $read.append(item)
					$pos = next
				}
				Unended => return { read: $read, warnings: ["item key at byte ${$pos.to_str()} has no end, rest of tag skipped"] }
			}
		}
		short = Model.texts_if([($read.len() < count, "tag says ${count.to_str()} items, ${$read.len().to_str()} read")])
		{ read: $read, warnings: short }
	}

	## The item at `pos` and where the next one starts, or Unended when its
	## key has no end.
	item_at = |d, base, pos, version| {
		size = Bytes.le32(d, pos)
		item_flags = Bytes.le32(d, pos + 4)
		key_start = pos + Ape.item_header
		# A key ends in a NUL, so the window holds one past the longest.
		window = d.sublist({ start: key_start, len: Ape.max_key + 1 })
		key_len = window.keep_until(|x| x == 0).len()
		if key_len == window.len() return Unended
		key_bytes = window.take_first(key_len)
		key = Ape.lower(key_bytes)
		data_start = key_start + key_len + 1
		room = Bytes.sat_sub(d.len(), data_start)
		data = d.sublist({ start: data_start, len: U64.min(size, room) })
		# APEv1 has no item types: every item is text.
		kind = if (version == V1) TextItem else Ape.item_kind(item_flags)
		text_kind = kind == TextItem or kind == Locator
		too_big = text_kind and data.len() > Model.max_text
		utf8 = too_big or Str.from_utf8(data).is_ok()
		flags = Model.texts_if([(version != V1 and Ape.flag(item_flags, Ape.read_only_bit), "read-only")])
		notes = Model.texts_if([
			(key_len == 0 or !key_bytes.all(Bytes.is_printable), "item key is not printable ASCII"),
			(size > room, "item says ${size.to_str()} bytes, ${room.to_str()} left in tag"),
			(text_kind and !utf8 and version != V1, "not valid UTF-8, read as Latin-1"),
			(kind == ReservedItem, "reserved item type, shown as binary"),
		])
		frame = |more_flags, body| { id: Bytes.latin1(key_bytes), offset: base + data_start, size, flags: flags.concat(more_flags), warnings: notes, encoding: Missing, body }
		next = data_start + size
		# APE text is UTF-8.
		match (kind, too_big) {
			(TextItem, True) => Read({ frame: { ..frame([], TooBig({ size: data.len(), unsync: NotUnsynchronized })), encoding: Known(Utf8) }, keyed: [{ key, text: TooBig(data.len()) }] }, next)
			(TextItem, False) => {
				values = Ape.split_values(data)
				Read({ frame: { ..frame([], Text(values.map(Model.plain))), encoding: Known(Utf8) }, keyed: [{ key, text: Values(values) }] }, next)
			}
			(Locator, True) => Read({ frame: frame(["external"], TooBig({ size: data.len(), unsync: NotUnsynchronized })), keyed: [] }, next)
			(Locator, False) => Read({ frame: frame(["external"], Url(Ape.text(data))), keyed: [] }, next)
			_ if key.starts_with("cover art") => Read({ frame: frame(["binary"], Ape.cover(key, data)), keyed: [{ key, text: Values([]) }] }, next)
			_ => Read({ frame: frame(["binary"], Unknown({ preview: Bytes.hex(data) })), keyed: [{ key, text: Values([]) }] }, next)
		}
	}

	clean = |items| {
		first = |keys| Ape.first_value(items, keys)
		track = Model.position(first(["track"]))
		disc = Model.position(first(["disc", "discnumber"]))
		date = Model.date_from(first(["year", "date"]))
		genres = items.keep_if(|item| item.key == "genre").join_map(|item| Ape.values_of(item).map(Str.trim)).keep_if(|v| v != "")
		{
			..Model.empty_clean,
			title: first(["title"]),
			artist: first(["artist"]),
			album: first(["album"]),
			album_artist: first(["album artist", "albumartist"]),
			track,
			disc,
			date,
			genres: Model.distinct(genres),
			comment: first(["comment"]),
			bpm: Model.tempo_from(first(["bpm"])),
			key: Model.key_from(first(["key", "initialkey"])),
			energy: Model.energy_from(first(["energylevel"])),
			compilation: Model.flag(first(["compilation"])),
			composer: first(["composer"]),
			grouping: first(["grouping", "contentgroup"]),
			lyrics: first(["lyrics"]) != Missing,
		}
	}

	## The values of the first item among `keys` that has text, joined, or
	## the size of that item when it is too big to read.
	first_value : List(Keyed), List(Str) -> Model.Source
	first_value = |items, keys|
		items
			.keep_if(|item| keys.contains(item.key))
			.map(
				|item| match item.text {
					Values(values) => Known(Model.joined(values))
					TooBig(size) => TooBig(size)
				},
			)
			.find_first(|v| v != Known("")) ?? Missing

	## An item's text values; none for one too big to read.
	values_of : Keyed -> List(Str)
	values_of = |item| match item.text {
		Values(values) => values
		TooBig(_) => []
	}

	## NUL-separated values, with the empty one after a final NUL dropped.
	split_values : List(U8) -> List(Str)
	split_values = |d| {
		pieces = d.split_on(0)
		kept = if (pieces.last() == Ok([])) pieces.drop_last(1) else pieces
		kept.map(Ape.text)
	}

	## UTF-8, or Latin-1 when the bytes are not valid UTF-8.
	text : List(U8) -> Str
	text = |b| match Str.from_utf8(b) {
		Ok(s) => s
		Err(_) => Bytes.latin1(b)
	}

	## Keys compare without regard to ASCII case.
	lower : List(U8) -> Str
	lower = |b| Bytes.latin1(b.map(|x| if (Bytes.is_upper(x)) x + ('a' - 'A') else x))

	## A "Cover Art (...)" item: the file name, a NUL, then the image. The
	## key names the picture type; the image's first bytes name its format.
	cover : Str, List(U8) -> Model.Body
	cover = |key, data| {
		name_end = data.find_first_index(|x| x == 0) ?? data.len()
		image = data.drop_first(name_end + 1)
		mime = match image {
			_ if image.starts_with(Bytes.jpeg_start) => "image/jpeg"
			_ if image.starts_with(Bytes.png_start) => "image/png"
			_ if image.starts_with(Bytes.gif_start) => "image/gif"
			_ => ""
		}
		kind = match key {
			_ if key.contains("front") => Model.front_cover
			_ if key.contains("back") => Model.back_cover
			_ => Model.other_picture
		}
		Picture({ mime, kind, desc: Bytes.latin1(data.take_first(name_end)), size: image.len(), data: image, after: Missing })
	}

	magic_at : List(U8), U64 -> Bool
	magic_at = |b, i| b.sublist({ start: i, len: Ape.magic.len() }) == Ape.magic

	## True when bit number `bit` of `word` is set.
	flag : U64, U8 -> Bool
	flag = |word, bit| U64.bitwise_and(U64.shr_zf_wrap(word, bit), 1) == 1
}

## An item's key in lowercase, for the clean record, with its text values,
## or its size when it is too big to read.
Keyed : { key : Str, text : [Values(List(Str)), TooBig(U64)] }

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
	t.kind == Ape(V2)
		and t.flags == ["header", "footer"]
		and t.warnings == []
		and t.frames.len() == 8
		and c.title == Known("Sample Title")
		and c.artist == Known("One; Two")
		and Model.number_of(c.track) == Known(3)
		and Model.total_of(c.track) == Known(12)
		and Model.date_text(c) == Known("1999")
		and c.genres == ["Ambient"]
		and c.pictures == 1
		and t.frames.map(|f| f.flags).get(5) == Ok(["binary"])
		and t.frames.map(|f| f.flags).get(6) == Ok(["external"])
		and t.frames.map(|f| f.id).get(7) == Ok("replaygain_track_gain")
		and t.frames.map(|f| f.encoding) == [Known(Utf8), Known(Utf8), Known(Utf8), Known(Utf8), Known(Utf8), Missing, Missing, Known(Utf8)]
}

# APEv1: footer only, Latin-1 text with a final NUL.
expect {
	le = |v| [v % 256, (v // 256) % 256, 0, 0].map(|x| x.to_u8_wrap())
	items = le(5).concat(le(0)).concat("Title".to_utf8()).concat([0, 0x63, 0x61, 0x66, 0xE9, 0])
	foot = "APETAGEX".to_utf8().concat(le(1000)).concat(le(items.len() + 32)).concat(le(1)).concat(List.repeat(0, 12))
	t = Ape.read(items.concat(foot))
	t.kind == Ape(V1) and t.warnings == [] and t.frames.map(|f| f.warnings) == [[]] and t.clean.title == Known("caf\u(e9)")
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

# A cover art item becomes a picture: file name as description, image after the NUL.
expect {
	image = [0xFF, 0xD8, 0xFF, 0xE0]
	body = Ape.cover("cover art (front)", "front.jpg".to_utf8().concat([0]).concat(image))
	body == Picture({ mime: "image/jpeg", kind: 3, desc: "front.jpg", size: 4, data: image, after: Missing })
}

# A text item over Model.max_text bytes is not decoded: its frame says it is
# too big, and the clean field it would give is TooBig.
expect {
	le = |v| [v % 256, (v // 256) % 256, (v // 65536) % 256, v // 16777216].map(|x| x.to_u8_wrap())
	item = |key, value| le(value.len()).concat(le(0)).concat(key.to_utf8()).concat([0]).concat(value)
	n = Model.max_text + 1
	items = item("Title", List.repeat('a', n)).concat(item("Genre", List.repeat('b', n))).concat(item("Artist", "Someone".to_utf8()))
	footer = "APETAGEX".to_utf8().concat(le(2000)).concat(le(items.len() + 32)).concat(le(3)).concat(le(0)).concat(List.repeat(0, 8))
	t = Ape.read(items.concat(footer))
	t.frames.map(|f| (f.body, f.encoding)).take_first(1) == [(TooBig({ size: n, unsync: NotUnsynchronized }), Known(Utf8))]
		and t.warnings == []
		and t.clean.title == TooBig(n)
		and t.clean.artist == Known("Someone")
		and t.clean.genres == []
}
