## Reads the iTunes-style tags in an MP4 file's moov box into a typed tag.
##
## The region is one whole moov box, header included, as the host found it in
## the file. The tags live at moov/udta/meta/ilst: one box per item, named by
## its four-byte type ("©nam", "trkn", "----"), each holding one or more data
## boxes with a type code and the value. Nothing here trusts a size field:
## every box is checked against its parent, a broken box ends its level with
## a warning, and the walk follows the fixed path down, never recursing.

import Bytes
import JsonOut
import Model
import Names

Mp4 :: [].{

	## The type of the box a region is.
	moov_type : List(U8)
	moov_type = "moov".to_utf8()

	## The tag for one moov region.
	read : List(U8) -> Model.Tag
	read = |moov| {
		found = Mp4.items_of(moov)
		frames = found.items.join_map(Mp4.frames_of)
		{
			kind: Mp4,
			size: moov.len(),
			flags: found.flags,
			warnings: found.warnings,
			frames,
			clean: Mp4.clean_of(found.items),
		}
	}

	# Boxes

	## The length of a box header, a 4-byte size and a 4-byte type, and of one
	## with a 64-bit size after them (ISO 14496-12 section 4.2).
	box_header : U64
	box_header = 8

	large_box_header : U64
	large_box_header = 16

	## The version and flags that start a full box's body.
	full_box_len : U64
	full_box_len = 4

	## The boxes laid end to end in `b` from `from` to `to`. A box whose size
	## is too small for its header or runs past `to` ends the walk with a
	## warning. Fewer than 8 bytes left over at the end are padding.
	boxes : List(U8), U64, U64, Str -> { boxes : List(Atom), warnings : List(Str) }
	boxes = |b, from, to, place| {
		var $pos = from
		var $out = []
		while $pos + Mp4.box_header <= to {
			size32 = Bytes.be32(b, $pos)
			left = to - $pos
			# A size of 1 says a 64-bit size follows the type; 0, that the box
			# runs to the end.
			(size, header) = match size32 {
				1 => (Bytes.be64(b, $pos + Mp4.box_header), Mp4.large_box_header)
				0 => (left, Mp4.box_header)
				_ => (size32, Mp4.box_header)
			}
			kind = Bytes.latin1(b.sublist({ start: $pos + 4, len: 4 }))
			if size < header or size > left return { boxes: $out, warnings: ["${place}: box \"${kind}\" at byte ${$pos.to_str()} says ${size.to_str()} bytes, ${left.to_str()} left; rest skipped"] }
			$out = $out.append({ kind, start: $pos, body: $pos + header, end: $pos + size })
			$pos = $pos + size
		}
		{ boxes: $out, warnings: [] }
	}

	## The boxes of one kind among `bs`.
	only : List(Atom), Str -> List(Atom)
	only = |bs, kind| bs.keep_if(|x| x.kind == kind)

	## Finds every udta/meta/ilst in the moov box and reads its items.
	items_of : List(U8) -> { items : List(Item), flags : List(Str), warnings : List(Str) }
	items_of = |moov| {
		header = if (Bytes.be32(moov, 0) == 1) Mp4.large_box_header else Mp4.box_header
		top = Mp4.boxes(moov, header, moov.len(), "moov")
		udtas = Mp4.only(top.boxes, "udta")
		udta_reads = udtas.map(|udta| Mp4.udta_items(moov, udta))
		moov_warnings = Model.texts_if([
			(!Mp4.only(top.boxes, "meta").is_empty(), "moov holds a meta box of its own (QuickTime metadata), not read"),
			(udtas.len() > 1, "${udtas.len().to_str()} udta boxes in moov, all read"),
			(udtas.is_empty(), "no udta box: the file holds no iTunes tags"),
		])
		{
			items: udta_reads.join_map(|r| r.items),
			flags: Model.texts_if([(udta_reads.any(|r| r.quicktime), "quicktime-meta")]),
			warnings: top.warnings.concat(moov_warnings).concat(udta_reads.join_map(|r| r.warnings)),
		}
	}

	## The items of every meta/ilst in one udta box, and whether any meta is
	## QuickTime-style.
	udta_items : List(U8), Atom -> { items : List(Item), quicktime : Bool, warnings : List(Str) }
	udta_items = |moov, udta| {
		inner = Mp4.boxes(moov, udta.body, udta.end, "udta")
		metas = Mp4.only(inner.boxes, "meta")
		loose = inner.boxes.keep_if(|x| x.kind.starts_with("\u(a9)")).map(|x| x.kind)
		meta_reads = metas.map(|meta| Mp4.meta_items(moov, meta))
		udta_warnings = Model.texts_if([
			(!loose.is_empty(), "udta holds QuickTime text items outside meta, not read: ${Str.join_with(loose, " ")}"),
			(metas.is_empty(), "udta has no meta box"),
			(metas.len() > 1, "${metas.len().to_str()} meta boxes in udta, all read"),
		])
		{
			items: meta_reads.join_map(|r| r.items),
			quicktime: meta_reads.any(|r| r.quicktime),
			warnings: inner.warnings.concat(udta_warnings).concat(meta_reads.join_map(|r| r.warnings)),
		}
	}

	## The items of every ilst in one meta box, and whether the meta is
	## QuickTime-style.
	meta_items : List(U8), Atom -> { items : List(Item), quicktime : Bool, warnings : List(Str) }
	meta_items = |moov, meta| {
		# iTunes writes meta as a full box (4 bytes of version and flags);
		# QuickTime-style meta starts with its children, hdlr first.
		quicktime = Mp4.kind_at(moov, meta.body + Mp4.full_box_len) == "hdlr"
		children = Mp4.boxes(moov, if (quicktime) meta.body else meta.body + Mp4.full_box_len, meta.end, "meta")
		ilsts = Mp4.only(children.boxes, "ilst")
		entries = ilsts.map(|ilst| Mp4.boxes(moov, ilst.body, ilst.end, "ilst"))
		{
			items: entries.join_map(|e| e.boxes.map(|entry| Mp4.read_item(moov, entry))),
			quicktime,
			warnings: children.warnings.concat(Model.texts_if([(ilsts.is_empty(), "meta has no ilst box")])).concat(entries.join_map(|e| e.warnings)),
		}
	}

	kind_at : List(U8), U64 -> Str
	kind_at = |b, pos| Bytes.latin1(b.sublist({ start: pos, len: 4 }))

	# Items

	## One ilst item: its data boxes decoded by type, and for a free-form
	## "----" item the mean and name that make up its key.
	read_item : List(U8), Atom -> Item
	read_item = |b, entry| {
		id = entry.kind
		inner = Mp4.boxes(b, entry.body, entry.end, id)
		datas = Mp4.only(inner.boxes, "data").map(|child| Mp4.data_of(b, id, child))
		count_warning = match datas {
			[] => ["item holds no data box"]
			[_, _, ..] if id != "covr" => ["item holds ${datas.len().to_str()} data boxes"]
			_ => []
		}
		# A later mean or name box wins over an earlier one.
		last_text = |kind| inner.boxes.keep_if(|x| x.kind == kind).last().map_ok(|x| Mp4.full_box_text(b, x)) ?? ""
		mean = last_text("mean")
		name = last_text("name")
		desc = if (id == "----") (if (mean == "") name else "${mean}:${name}") else ""
		others = inner.boxes.keep_if(|x| x.kind != "data" and x.kind != "mean" and x.kind != "name")
		contents = match (others, inner.boxes) {
			([_, ..], _) => Str.join_with(others.map(|x| "${x.kind} (${(x.end - x.start).to_str()} bytes)"), ", ")
			(_, []) => Bytes.hex(b.sublist({ start: entry.body, len: entry.end - entry.body }))
			_ => ""
		}
		{
			id,
			desc,
			offset: entry.start,
			size: entry.end - entry.start,
			types: datas.keep_oks(|d| d.code).fold([], |seen, code| if (seen.contains(code)) seen else seen.append(code)),
			values: datas.join_map(|d| d.values),
			contents,
			warnings: inner.warnings.concat(datas.join_map(|d| d.warnings)).concat(count_warning),
		}
	}

	## The length of a data box's header: a zero byte and the 3-byte type code,
	## then a 4-byte locale.
	data_header : U64
	data_header = 8

	## What a data box's type code says it holds (the well-known types of
	## Apple's QuickTime File Format metadata).
	DataType : [Implicit, Utf8Data, Utf16Data, JpegData, PngData, SignedData, UnsignedData, BmpData, OtherData(U64)]

	data_type : U64 -> DataType
	data_type = |code| match code {
		0 => Implicit
		1 => Utf8Data
		2 => Utf16Data
		13 => JpegData
		14 => PngData
		21 => SignedData
		22 => UnsignedData
		27 => BmpData
		_ => OtherData(code)
	}

	## One data box decoded: its type code, unless it is too short for its
	## header, its values and its warnings.
	data_of : List(U8), Str, Atom -> { code : Try(U64, [TooShort]), values : List(Value), warnings : List(Str) }
	data_of = |b, id, child| {
		if child.end < child.body + Mp4.data_header return { code: Err(TooShort), values: [], warnings: ["data box of ${(child.end - child.start).to_str()} bytes is too short for its header"] }
		code = Bytes.be24(b, child.body + 1)
		decoded = Mp4.value_of(id, code, b.sublist({ start: child.body + Mp4.data_header, len: child.end - child.body - Mp4.data_header }))
		{ code: Ok(code), values: decoded.values, warnings: decoded.warnings }
	}

	## The text of a mean or name box, after its 4 bytes of version and flags.
	full_box_text : List(U8), Atom -> Str
	full_box_text = |b, x| {
		start = x.body + Mp4.full_box_len
		len = if (x.end > start) x.end - start else 0
		Str.from_utf8_lossy(b.sublist({ start, len }))
	}

	## The widest integer read, in bytes.
	max_int_len : U64
	max_int_len = 8

	## A data box's value by its type code. Implicit is for values whose
	## meaning the item implies (trkn and disk pairs, numbers).
	value_of : Str, U64, List(U8) -> { values : List(Value), warnings : List(Str) }
	value_of = |id, code, d| {
		kind = Mp4.data_type(code)
		numeric = kind == SignedData or kind == UnsignedData or (kind == Implicit and Mp4.numeric_items.contains(id))
		match kind {
			Utf8Data | Utf16Data if d.len() > Model.max_text => { values: [TooBig(d.len())], warnings: [] }
			Utf8Data => Mp4.utf8_values(d)
			Utf16Data => { values: [Text(Str.from_utf16_be_lossy(d))], warnings: [] }
			JpegData | PngData | BmpData => Mp4.image_value(code, d)
			_ if id == "covr" => Mp4.image_value(code, d)
			_ if numeric and (d.is_empty() or d.len() > Mp4.max_int_len) => { values: [Bytes(d)], warnings: ["integer of ${d.len().to_str()} bytes"] }
			_ if numeric => { values: [Mp4.integer(d, kind == SignedData)], warnings: [] }
			Implicit if id == "trkn" or id == "disk" => Mp4.pair_value(id, d)
			_ => { values: [Bytes(d)], warnings: [] }
		}
	}

	## An image, with a warning when neither its type code nor its first
	## bytes name a format.
	image_value : U64, List(U8) -> { values : List(Value), warnings : List(Str) }
	image_value = |code, d| {
		mime = Mp4.image_mime(code, d)
		{ values: [Image(code, mime, d)], warnings: if (mime == "") ["image of data type ${code.to_str()} in an unknown format"] else [] }
	}

	## Items whose implicit (type 0) data is a big-endian unsigned integer.
	numeric_items : List(Str)
	numeric_items = ["tmpo", "cpil", "gnre", "rtng", "stik", "pgap", "hdvd", "pcst", "tvsn", "tves", "akID", "cnID", "atID", "plID", "geID", "sfID", "cmID"]

	## UTF-8 text. Fixed-size fields some writers fill with NULs: the NULs are
	## cut, and text on both sides of an inner NUL becomes separate values.
	utf8_values : List(U8) -> { values : List(Value), warnings : List(Str) }
	utf8_values = |d| {
		bad = match Str.from_utf8(d) {
			Ok(_) => []
			Err(_) => ["text is not valid UTF-8"]
		}
		if d.contains(0) {
			parts = d.split_on(0).keep_if(|p| !p.is_empty())
			texts = if (parts.is_empty()) [""] else parts.map(Str.from_utf8_lossy)
			{ values: texts.map(|x| Text(x)), warnings: bad.append("text holds NUL bytes, cut") }
		} else {
			{ values: [Text(Str.from_utf8_lossy(d))], warnings: bad }
		}
	}

	image_mime : U64, List(U8) -> Str
	image_mime = |code, d| {
		kind = Mp4.data_type(code)
		match d {
			_ if kind == JpegData or d.starts_with(Bytes.jpeg_start) => "image/jpeg"
			_ if kind == PngData or d.starts_with(Bytes.png_start) => "image/png"
			_ if kind == BmpData or d.starts_with(Bytes.bmp_start) => "image/bmp"
			_ if d.starts_with(Bytes.gif_start) => "image/gif"
			_ => ""
		}
	}

	## A big-endian integer of 1 to 8 bytes, signed or not.
	integer : List(U8), Bool -> Value
	integer = |d, signed| {
		v = d.fold(0, |acc, x| U64.shl_wrap(acc, 8) + x.to_u64())
		top = Bytes.byte(d, 0) >= Bytes.high_bit
		match (signed and top, d.len()) {
			(False, _) => Num({ neg: False, mag: v })
			(_, n) if n == Mp4.max_int_len => Num({ neg: True, mag: (U64.highest - v) + 1 })
			_ => Num({ neg: True, mag: U64.shl_wrap(1, (d.len() * 8).to_u8_wrap()) - v })
		}
	}

	## The usual lengths of trkn and disk data.
	trkn_len : U64
	trkn_len = 8

	disk_len : U64
	disk_len = 6

	## trkn and disk: two reserved bytes, the number, the total, and for trkn
	## two more reserved bytes. Shorter or longer data is read as far as it goes.
	pair_value : Str, List(U8) -> { values : List(Value), warnings : List(Str) }
	pair_value = |id, d| {
		n = d.len()
		odd = if (n == Mp4.trkn_len or n == Mp4.disk_len) [] else ["${id} data is ${n.to_str()} bytes, not ${(if (id == "trkn") Mp4.trkn_len else Mp4.disk_len).to_str()}"]
		if n < 4 {
			{ values: [Bytes(d)], warnings: odd }
		} else {
			{ values: [Pair(Bytes.be16(d, 2), if (n >= 6) Bytes.be16(d, 4) else 0)], warnings: odd }
		}
	}

	# Frames

	## The frames for one item: one per item, or one per picture for covr.
	frames_of : Item -> List(Model.Frame)
	frames_of = |item| {
		flags = item.types.map(Mp4.type_name)
		frame = |body| { id: item.id, offset: item.offset, size: item.size, flags, warnings: item.warnings, encoding: Missing, body }
		texts = item.values.map(|v| Mp4.value_text(item.id, v))
		joined = Str.join_with(texts, "; ")
		if item.id == "covr" and !item.values.is_empty() {
			return item.values.map(
				|v| match v {
					Image(code, mime, data) => { ..frame(Picture({ mime, kind: Model.front_cover, desc: "", size: data.len(), data, after: Missing })), flags: [Mp4.type_name(code)] }
					_ => frame(Unknown({ preview: Mp4.value_text(item.id, v) }))
				},
			)
		}
		if item.values.is_empty() return [frame(Unknown({ preview: item.contents }))]
		match Mp4.too_big(item) {
			Ok(size) => return [{ ..frame(TooBig({ size, unsync: NotUnsynchronized })), encoding: Mp4.text_encoding(item.types) }]
			Err(Fits) => {}
		}
		match item.id {
			"----" => [{ ..frame(UserText({ desc: item.desc, values: texts.map(Model.plain) })), encoding: Mp4.text_encoding(item.types) }]
			"\u(a9)cmt" => [{ ..frame(Comment({ lang: "", desc: "", text: Model.plain(joined) })), encoding: Mp4.text_encoding(item.types) }]
			"\u(a9)lyr" => [{ ..frame(Lyrics({ lang: "", desc: "", text: Model.plain(joined) })), encoding: Mp4.text_encoding(item.types) }]
			_ => [{ ..frame(Text(texts.map(Model.plain))), encoding: Mp4.text_encoding(item.types) }]
		}
	}

	## The text encoding an item's data boxes declare by their type, when they
	## all declare the same one: UTF-8, or UTF-16 big-endian without a byte
	## order mark. Numbers, pairs and images declare none.
	text_encoding : List(U64) -> Model.Opt(Model.TextEncoding)
	text_encoding = |types| match types {
		[first, ..] if types.all(|code| code == first) =>
			match Mp4.data_type(first) {
				Utf8Data => Known(Utf8)
				Utf16Data => Known(Utf16Be)
				_ => Missing
			}
		_ => Missing
	}

	type_name : U64 -> Str
	type_name = |code| match Mp4.data_type(code) {
		Implicit => "implicit"
		Utf8Data => "utf-8"
		Utf16Data => "utf-16"
		JpegData => "jpeg"
		PngData => "png"
		SignedData => "integer"
		UnsignedData => "unsigned"
		BmpData => "bmp"
		OtherData(n) => "type ${n.to_str()}"
	}

	## One value as text: gnre and rtng numbers get their names, pairs read
	## "3/12", images their format and size, other bytes a hex preview.
	value_text : Str, Value -> Str
	value_text = |id, v| match v {
		Text(s) => s
		Num({ neg: True, mag }) => "-${mag.to_str()}"
		Num({ neg: False, mag }) if id == "gnre" => "${mag.to_str()} ${Mp4.genre(mag) ?? "unknown"}"
		Num({ neg: False, mag }) if id == "rtng" => "${mag.to_str()} ${Mp4.advisory(mag)}"
		Num({ mag, .. }) => mag.to_str()
		Pair(n, total) => if (total == 0) n.to_str() else "${n.to_str()}/${total.to_str()}"
		Image(_, mime, data) => "${if (mime == "") "image" else mime}, ${data.len().to_str()} bytes"
		TooBig(size) => "text, ${size.to_str()} bytes"
		Bytes(d) => Bytes.hex(d)
	}

	## gnre holds an ID3v1 genre number plus one.
	genre : U64 -> Try(Str, [NotFound])
	genre = |n| if (n == 0) Err(NotFound) else Names.genre(n - 1)

	## rtng is the content advisory, not a star rating.
	advisory : U64 -> Str
	advisory = |n| match n {
		0 => "none"
		1 => "explicit"
		2 => "clean"
		4 => "explicit"
		_ => "unknown"
	}

	# The clean record

	clean_of : List(Item) -> Model.Clean
	clean_of = |items| {
		text = |id| Mp4.first_text(items, |item| item.id == id)
		free = |names| Mp4.first_text(items, |item| item.id == "----" and names.contains(item.desc))
		track = Mp4.position(items, "trkn")
		disc = Mp4.position(items, "disk")
		date = Model.date_from(text("\u(a9)day"))
		bpm = Mp4.first_number(items, "tmpo")
		compilation = Mp4.first_number(items, "cpil")
		key_names = ["com.apple.iTunes:initialkey", "com.apple.iTunes:KEY", "com.apple.iTunes:key"]
		{
			..Model.empty_clean,
			title: text("\u(a9)nam"),
			artist: text("\u(a9)ART"),
			album: text("\u(a9)alb"),
			album_artist: text("aART"),
			track,
			disc,
			date,
			genres: match Mp4.texts_of(items, "\u(a9)gen") {
				[_, ..] as names => names.take_first(Model.max_values)
				[] => match Mp4.first_number(items, "gnre") {
					Known(n) => match Mp4.genre(n) {
						Ok(name) => [name]
						Err(_) => []
					}
					Missing => []
				}
			},
			comment: text("\u(a9)cmt"),
			# A number gets the checks text gets. 0 is no tempo, since a number
			# can't be left empty.
			bpm: match bpm {
				Known(0) => Missing
				Known(n) => Model.tempo_from(Known(n.to_str()))
				Missing => Model.tempo_from(text("tmpo"))
			},
			key: Model.key_from(free(key_names)),
			energy: Model.energy_from(free(["com.apple.iTunes:EnergyLevel", "com.apple.iTunes:ENERGYLEVEL"])),
			dj_data: Model.texts_if([
				(items.any(|i| i.id == "NITR" or i.desc.starts_with("com.native-instruments")), "Traktor"),
				(items.any(|i| i.desc.starts_with("com.serato")), "Serato"),
			]),
			traktor: Missing,
			compilation: match compilation {
				Known(n) => Known(n != 0)
				Missing => Missing
			},
			composer: text("\u(a9)wrt"),
			grouping: text("\u(a9)grp"),
			work: text("\u(a9)wrk"),
			movement_name: text("\u(a9)mvn"),
			movement: Model.position_of(Mp4.unset_zero(Mp4.first_number(items, "\u(a9)mvi")), Mp4.unset_zero(Mp4.first_number(items, "\u(a9)mvc"))),
			pictures: items.keep_if(|i| i.id == "covr").join_map(|i| i.values).count_if(
				|v| match v {
					Image(_, _, _) => True
					_ => False
				},
			),
			lyrics: text("\u(a9)lyr") != Missing,
		}
	}

	## Every non-empty text value of the items with this ID, in order.
	texts_of : List(Item), Str -> List(Str)
	texts_of = |items, id|
		items
			.keep_if(|it| it.id == id)
			.join_map(|it| it.values)
			.keep_oks(|v| match v {
				Text(t) => Ok(t.trim())
				_ => Err(NotText)
			})
			.keep_if(|t| t != "")
			.fold([], |seen, t| if (seen.contains(t)) seen else seen.append(t))

	## The text values of the first matching item that has any, trimmed and
	## joined.
	## The text values of the first picked item that has any, joined, or
	## the size of that item's text when it is too big to read.
	first_text : List(Item), (Item -> Bool) -> Model.Source
	first_text = |items, pick|
		items
			.keep_if(pick)
			.map(
				|item| match Mp4.too_big(item) {
					Ok(size) => TooBig(size)
					Err(Fits) => Known(Model.joined(item.values.keep_if(Mp4.is_text).map(|v| Mp4.value_text(item.id, v))))
				},
			)
			.find_first(|s| s != Known("")) ?? Missing

	## The size of an item's first text value too big to read.
	too_big : Item -> Try(U64, [Fits])
	too_big = |item|
		item.values.keep_oks(
			|v| match v {
				TooBig(size) => Ok(size)
				_ => Err(Fits)
			},
		).first().map_err(|_| Fits)

	is_text : Value -> Bool
	is_text = |v| match v {
		Text(_) => True
		_ => False
	}

	## The first non-negative number among the values of the items with this
	## ID, or text that reads as one.
	first_number : List(Item), Str -> Model.Opt(U64)
	first_number = |items, id|
		items
			.keep_if(|item| item.id == id)
			.join_map(|item| item.values)
			.map(
				|v| match v {
					Num({ neg: False, mag }) => Known(mag)
					Text(s) => Model.number(s)
					_ => Missing
				},
			)
			.find_first(|n| n != Missing) ?? Missing

	## trkn or disk as number and total, from a binary pair or from text such
	## as "3/12". Zero means not set.
	position : List(Item), Str -> Model.Field(Model.Position)
	position = |items, id|
		items
			.keep_if(|item| item.id == id)
			.join_map(|item| item.values)
			.keep_oks(
				|v| match v {
					Pair(n, total) => Ok(Model.position_of(Mp4.nonzero(n), Mp4.nonzero(total)))
					Text(s) => Ok(Model.position(Known(s)))
					TooBig(size) => Ok(TooBig(size))
					_ => Err(NotPosition)
				},
			)
			.first() ?? Missing

	## A number where 0 means not set, as iTunes writes empty movement atoms.
	unset_zero : Model.Opt(U64) -> Model.Opt(U64)
	unset_zero = |n| match n {
		Known(0) => Missing
		_ => n
	}

	nonzero : U64 -> Model.Opt(U64)
	nonzero = |n| if (n == 0) Missing else Known(n)

	# Audio

	## The first sound track in a moov box: moov/trak/mdia whose hdlr names
	## "soun", its mdhd length and the sample entry in minf/stbl/stsd. Err
	## when the box holds no sound track that can be read.
	audio : List(U8) -> Try(Model.Mp4Track, [NoSound])
	audio = |moov| {
		header = if (Bytes.be32(moov, 0) == 1) Mp4.large_box_header else Mp4.box_header
		traks = Mp4.only(Mp4.boxes(moov, header, moov.len(), "moov").boxes, "trak")
		mdias = traks.keep_oks(|trak| Mp4.first_child(moov, trak, "mdia"))
		mdia = mdias.find_first(|m| Mp4.handler(moov, m) == Mp4.sound_handler) ? |_| NoSound
		duration = Mp4.media_duration(moov, mdia) ? |_| NoSound
		stbl = ["minf", "stbl"].fold_try(mdia, |at, kind| Mp4.first_child(moov, at, kind)) ? |_| NoSound
		stsd = Mp4.first_child(moov, stbl, "stsd") ? |_| NoSound
		entry = Mp4.boxes(moov, stsd.body + Mp4.stsd_entries_at, stsd.end, "stsd").boxes.first() ? |_| NoSound
		{ codec, sound } = Mp4.sound_entry(moov, entry)
		Ok({
			codec,
			sample_rate: sound.sample_rate,
			channels: sound.channels,
			bits: sound.bits,
			bytes: Model.opt(Mp4.first_child(moov, stbl, "stsz").map_ok(|stsz| Mp4.sample_bytes(moov, stsz))),
			duration,
			encoder: Model.opt(Mp4.texts_of(Mp4.items_of(moov).items, "\u(a9)too").first()),
		})
	}

	## The first box of a kind among the children of `parent`.
	first_child : List(U8), Atom, Str -> Try(Atom, [NotFound])
	first_child = |b, parent, kind| Mp4.boxes(b, parent.body, parent.end, parent.kind).boxes.find_first(|x| x.kind == kind)

	## The handler type of an hdlr box, which tells a sound track from
	## others: after its version and flags and a 4-byte predefined field.
	handler_at : U64
	handler_at = 8

	sound_handler : Str
	sound_handler = "soun"

	## The handler type in an mdia box's hdlr, or "" when it has none.
	handler : List(U8), Atom -> Str
	handler = |b, mdia| match Mp4.first_child(b, mdia, "hdlr") {
		Ok(hdlr) => Mp4.kind_at(b, hdlr.body + Mp4.handler_at)
		Err(_) => ""
	}

	## An mdhd box's time scale and duration (ISO 14496-12 section 8.4.2):
	## after the version and flags, version 1 has 64-bit creation and
	## modification times and duration, version 0 32-bit ones.
	media_duration : List(U8), Atom -> Try(Model.Duration, [NoDuration])
	media_duration = |b, mdia| {
		mdhd = Mp4.first_child(b, mdia, "mdhd") ? |_| NoDuration
		at = mdhd.body + Mp4.full_box_len
		(scale, units) =
			if (Bytes.byte(b, mdhd.body) == 1)
				(Bytes.be32(b, at + 16), Bytes.be64(b, at + 20))
			else
				(Bytes.be32(b, at + 8), Bytes.be32(b, at + 12))
		Model.Duration.from(units, scale).map_err(|_| NoDuration)
	}

	## Where an stsd box's first sample entry starts: after its version,
	## flags and entry count.
	stsd_entries_at : U64
	stsd_entries_at = 8

	## An audio sample entry (ISO 14496-12 section 12.2.3): 6 reserved bytes
	## and a data reference index, then a version, 6 more bytes, the channel
	## count, the sample size, 4 bytes and the sample rate in 16.16 fixed
	## point. QuickTime's version 1 adds 16 bytes before the child boxes,
	## version 2 36.
	entry_version_at : U64
	entry_version_at = 8

	entry_channels_at : U64
	entry_channels_at = 16

	entry_rate_at : U64
	entry_rate_at = 24

	entry_children_at : U64
	entry_children_at = 28

	## The codec of one sample entry, and its sample rate, channels and bits
	## per sample. ALAC's own config box gives the numbers its sample entry
	## can't hold, such as a rate over 65535; an mp4a entry holds MP3 when
	## its esds box says so, else AAC.
	sound_entry : List(U8), Atom -> { codec : Model.Mp4Codec, sound : Sound }
	sound_entry = |b, entry| {
		children_at = entry.body + Mp4.entry_children_at + match Bytes.be16(b, entry.body + Mp4.entry_version_at) {
			1 => 16
			2 => 36
			_ => 0
		}
		inner = { ..entry, body: children_at }
		plain = { channels: Bytes.be16(b, entry.body + Mp4.entry_channels_at), sample_rate: Bytes.be32(b, entry.body + Mp4.entry_rate_at) // 65536, bits: Missing }
		match entry.kind {
			"alac" => {
				sound = Mp4.first_child(b, inner, "alac").map_ok(|config| Mp4.alac_config(b, config)) ?? plain
				{ codec: Alac, sound }
			}
			"mp4a" => {
				codec = match Mp4.first_child(b, inner, "esds").map_ok(|esds| Mp4.object_type(b, esds)) {
					Ok(Known(t)) if Mp4.mp3_objects.contains(t) => Mp3
					_ => Aac
				}
				{ codec, sound: plain }
			}
			_ => { codec: OtherCodec(entry.kind), sound: plain }
		}
	}

	## An ALAC config box: after its version and flags, a 4-byte frame
	## length, a version byte, the bit depth, three tuning bytes, the
	## channel count, 2 + 4 + 4 bytes and the sample rate.
	alac_config : List(U8), Atom -> Sound
	alac_config = |b, config| {
		at = config.body + Mp4.full_box_len
		{ bits: Known(Bytes.byte(b, at + 5).to_u64()), channels: Bytes.byte(b, at + 9).to_u64(), sample_rate: Bytes.be32(b, at + 20) }
	}

	## The object types an MP4 decoder config gives MPEG-1 and MPEG-2 audio,
	## that is MP3 (ISO 14496-1, objectTypeIndication).
	mp3_objects : List(U64)
	mp3_objects = [0x69, 0x6B]

	## The descriptor tags in an esds box (ISO 14496-1 section 7.2): the ES
	## descriptor, which holds the decoder config.
	es_descriptor : U8
	es_descriptor = 0x03

	decoder_config : U8
	decoder_config = 0x04

	## The ES descriptor's flags: a dependent stream's ID, a URL and an OCR
	## stream's ID follow when set.
	es_bits : { depends : U8, url : U8, ocr : U8 }
	es_bits = { depends: 0x80, url: 0x40, ocr: 0x20 }

	## The object type of the decoder config in an esds box, Missing when
	## the descriptors aren't where they belong. The ES descriptor holds a
	## 2-byte ES ID and a flags byte, then the fields its flags call for.
	object_type : List(U8), Atom -> Model.Opt(U64)
	object_type = |b, esds| {
		es = Mp4.descriptor(b, esds.body + Mp4.full_box_len)
		if Bytes.byte(b, es.tag_at) != Mp4.es_descriptor return Missing
		flags = Bytes.byte(b, es.body + 2)
		after_flags = es.body + 3
		set = |bit| U8.bitwise_and(flags, bit) != 0
		depends_len = if (set(Mp4.es_bits.depends)) 2 else 0
		url_len = if (set(Mp4.es_bits.url)) 1 + Bytes.byte(b, after_flags + depends_len).to_u64() else 0
		ocr_len = if (set(Mp4.es_bits.ocr)) 2 else 0
		config = Mp4.descriptor(b, after_flags + depends_len + url_len + ocr_len)
		if Bytes.byte(b, config.tag_at) != Mp4.decoder_config return Missing
		Known(Bytes.byte(b, config.body).to_u64())
	}

	## The most bytes a descriptor's length takes: 7 bits each, the top bit
	## set on all but the last.
	max_length_bytes : U64
	max_length_bytes = 4

	## Where a descriptor's tag sits and where its body starts, past its
	## length.
	descriptor : List(U8), U64 -> { tag_at : U64, body : U64 }
	descriptor = |b, at| {
		var $pos = at + 1
		while $pos < at + 1 + Mp4.max_length_bytes and Bytes.byte(b, $pos) >= Bytes.high_bit {
			$pos = $pos + 1
		}
		{ tag_at: at, body: $pos + 1 }
	}

	## The bytes of a track's samples, from its stsz box (ISO 14496-12
	## section 8.7.3): after the version and flags, the size every sample
	## has, or 0 when each has its own, then the sample count, then each
	## sample's size when they differ.
	sample_bytes : List(U8), Atom -> U64
	sample_bytes = |b, stsz| {
		at = stsz.body + Mp4.full_box_len
		size = Bytes.be32(b, at)
		count = Bytes.be32(b, at + 4)
		if size != 0 return size * count
		sizes_at = at + 8
		# Whole entries only, as many as the box holds.
		sizes = b.sublist({ start: sizes_at, len: U64.min(count, Bytes.sat_sub(stsz.end, sizes_at) // 4) * 4 })
		sizes.chunks_of(4).map(|entry| Bytes.be32(entry, 0)).sum()
	}

	# Bytes
}


Atom : { kind : Str, start : U64, body : U64, end : U64 }

## The numbers of a sound sample entry.
Sound : { sample_rate : U64, channels : U64, bits : Model.Opt(U64) }

## One ilst item: where its box starts in the moov region and its size,
## header included. `contents` names the boxes in it other than data, mean
## and name, or previews its bytes when they are not boxes.
Item : { id : Str, desc : Str, offset : U64, size : U64, types : List(U64), values : List(Value), contents : Str, warnings : List(Str) }

Value : [
	Text(Str),
	Num({ neg : Bool, mag : U64 }),
	Pair(U64, U64),
	Image(U64, Str, List(U8)),
	Bytes(List(U8)),
	## Text over Model.max_text bytes, not decoded: its size.
	TooBig(U64),
]

# Tests. Fixtures are moov boxes built here from synthetic text.

be32_bytes : U64 -> List(U8)
be32_bytes = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())

box : List(U8), List(U8) -> List(U8)
box = |kind, body| be32_bytes(body.len() + 8).concat(kind).concat(body)

data_box : U64, List(U8) -> List(U8)
data_box = |code, value| box("data".to_utf8(), [0, 0, 0, code.to_u8_wrap(), 0, 0, 0, 0].concat(value))

## An iTunes item type: 0xA9 then three letters.
c : Str -> List(U8)
c = |s| [0xA9].concat(s.to_utf8())

## A moov box holding one udta/meta/ilst with these items, meta in iTunes style.
moov_with : List(U8) -> List(U8)
moov_with = |items| {
	hdlr = box("hdlr".to_utf8(), List.repeat(0, 25))
	meta = box("meta".to_utf8(), [0, 0, 0, 0].concat(hdlr).concat(box("ilst".to_utf8(), items)))
	box("moov".to_utf8(), box("mvhd".to_utf8(), List.repeat(0, 100)).concat(box("udta".to_utf8(), meta)))
}


# Every common item, a free-form item, and a cover.
expect {
	items =
		box(c("nam"), data_box(1, "Sample Title".to_utf8()))
			.concat(box(c("ART"), data_box(1, "Some Band".to_utf8())))
			.concat(box("aART".to_utf8(), data_box(1, "Various".to_utf8())))
			.concat(box(c("alb"), data_box(1, "Record".to_utf8())))
			.concat(box(c("grp"), data_box(1, "Set".to_utf8())))
			.concat(box(c("wrt"), data_box(1, "Writer".to_utf8())))
			.concat(box(c("day"), data_box(1, "2009-03-30T07:00:00Z".to_utf8())))
			.concat(box("trkn".to_utf8(), data_box(0, [0, 0, 0, 3, 0, 12, 0, 0])))
			.concat(box("disk".to_utf8(), data_box(0, [0, 0, 0, 1, 0, 2])))
			.concat(box("tmpo".to_utf8(), data_box(21, [0, 120])))
			.concat(box("cpil".to_utf8(), data_box(21, [1])))
			.concat(box("gnre".to_utf8(), data_box(0, [0, 18])))
			.concat(box(c("cmt"), data_box(1, "a note".to_utf8())))
			.concat(box(c("lyr"), data_box(1, "la la".to_utf8())))
			.concat(box("covr".to_utf8(), data_box(13, [0xFF, 0xD8, 1, 2]).concat(data_box(14, [0x89, 0x50, 0x4E, 0x47]))))
			.concat(box("----".to_utf8(), box("mean".to_utf8(), [0, 0, 0, 0].concat("com.apple.iTunes".to_utf8())).concat(box("name".to_utf8(), [0, 0, 0, 0].concat("iTunNORM".to_utf8()))).concat(data_box(1, " 0000".to_utf8()))))
	t = Mp4.read(moov_with(items))
	k = t.clean
	t.kind == Mp4
		and t.warnings == []
		and t.flags == []
		and t.frames.len() == 17
		and k.title == Known("Sample Title")
		and k.artist == Known("Some Band")
		and k.album_artist == Known("Various")
		and k.album == Known("Record")
		and k.grouping == Known("Set")
		and k.composer == Known("Writer")
		and Model.date_text(k) == Known("2009-03-30T07:00:00")
		and Model.clean_year(k) == Known(2009)
		and Model.number_of(k.track) == Known(3)
		and Model.total_of(k.track) == Known(12)
		and Model.number_of(k.disc) == Known(1)
		and Model.total_of(k.disc) == Known(2)
		and k.bpm == Known(12000)
		and k.compilation == Known(True)
		and k.genres == ["Rock"]
		and k.comment == Known("a note")
		and k.lyrics
		and k.pictures == 2
}

# Text items carry the encoding their data type declares: 1 UTF-8, 2 UTF-16
# big-endian, comments included. Numbers, pairs and items mixing types carry
# none.
expect {
	items =
		box(c("nam"), data_box(1, "T".to_utf8()))
			.concat(box(c("ART"), data_box(2, [0, 0x41])))
			.concat(box("tmpo".to_utf8(), data_box(21, [0, 120])))
			.concat(box("trkn".to_utf8(), data_box(0, [0, 0, 0, 3, 0, 12, 0, 0])))
			.concat(box(c("cmt"), data_box(1, "a note".to_utf8())))
			.concat(box(c("alb"), data_box(1, "A".to_utf8()).concat(data_box(2, [0, 0x42]))))
			.concat(box("----".to_utf8(), box("mean".to_utf8(), [0, 0, 0, 0].concat("com.apple.iTunes".to_utf8())).concat(box("name".to_utf8(), [0, 0, 0, 0].concat("MOOD".to_utf8()))).concat(data_box(1, "calm".to_utf8()))))
	t = Mp4.read(moov_with(items))
	t.frames.map(|f| f.encoding) == [Known(Utf8), Known(Utf16Be), Missing, Missing, Known(Utf8), Missing, Known(Utf8)]
		and t.frames.map(|f| f.body).get(1) == Ok(Text([Model.plain("A")]))
}

# Frame bodies: text, a numeric genre with its name, a cover's format and size,
# a free-form key.
expect {
	items =
		box(c("nam"), data_box(1, "T".to_utf8()))
			.concat(box("gnre".to_utf8(), data_box(0, [0, 18])))
			.concat(box("covr".to_utf8(), data_box(14, [0x89, 0x50, 0x4E, 0x47, 9])))
			.concat(box("----".to_utf8(), box("mean".to_utf8(), [0, 0, 0, 0].concat("com.apple.iTunes".to_utf8())).concat(box("name".to_utf8(), [0, 0, 0, 0].concat("initialkey".to_utf8()))).concat(data_box(1, "Am".to_utf8()))))
	t = Mp4.read(moov_with(items))
	bodies = t.frames.map(|f| f.body)
	ids = t.frames.map(|f| f.id)
	ids == ["\u(a9)nam", "gnre", "covr", "----"]
		and bodies.get(0) == Ok(Text([Model.plain("T")]))
		and bodies.get(1) == Ok(Text([Model.plain("18 Rock")]))
		and bodies.get(2) == Ok(Picture({ mime: "image/png", kind: 3, desc: "", size: 5, data: [0x89, 0x50, 0x4E, 0x47, 9], after: Missing }))
		and bodies.get(3) == Ok(UserText({ desc: "com.apple.iTunes:initialkey", values: [Model.plain("Am")] }))
		and t.clean.key == Model.key_from(Known("Am"))
		and (t.frames.get(2) ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Unknown({ preview: "" }) }).flags == ["png"]
}

# QuickTime-style meta, with no version and flags before hdlr.
expect {
	hdlr = box("hdlr".to_utf8(), List.repeat(0, 25))
	meta = box("meta".to_utf8(), hdlr.concat(box("ilst".to_utf8(), box(c("nam"), data_box(1, "Q".to_utf8())))))
	moov = box("moov".to_utf8(), box("udta".to_utf8(), meta))
	t = Mp4.read(moov)
	t.flags == ["quicktime-meta"] and t.clean.title == Known("Q") and t.warnings == []
}

# Census cases: an item with no data box but a box of its own, several data boxes in one item, text
# padded with NULs, trkn of odd length, disk as text, gnre past the table.
expect {
	items =
		box("NITR".to_utf8(), box("NTKB".to_utf8(), [1, 2]))
			.concat(box("tmpo".to_utf8(), data_box(21, [0, 90]).concat(data_box(21, [0, 91]))))
			.concat(box(c("nam"), data_box(1, "Padded".to_utf8().concat([0, 0, 0]))))
			.concat(box("trkn".to_utf8(), data_box(0, [0, 0, 0, 5])))
			.concat(box("disk".to_utf8(), data_box(1, "2/3".to_utf8())))
			.concat(box("gnre".to_utf8(), data_box(0, [0, 250])))
	t = Mp4.read(moov_with(items))
	w = t.frames.map(|f| f.warnings)
	k = t.clean
	t.frames.len() == 6
		and w.get(0) == Ok(["item holds no data box"])
		and t.frames.map(|f| f.body).get(0) == Ok(Unknown({ preview: "NTKB (10 bytes)" }))
		and w.get(1) == Ok(["item holds 2 data boxes"])
		and w.get(2) == Ok(["text holds NUL bytes, cut"])
		and w.get(3) == Ok(["trkn data is 4 bytes, not 8"])
		and k.title == Known("Padded")
		and k.bpm == Known(9000)
		and Model.number_of(k.track) == Known(5)
		and Model.total_of(k.track) == Missing
		and Model.number_of(k.disc) == Known(2)
		and Model.total_of(k.disc) == Known(3)
		and k.genres == []
}

# A broken item size ends the ilst with a warning; items before it are kept.
expect {
	good = box(c("nam"), data_box(1, "Kept".to_utf8()))
	broken = be32_bytes(5000).concat(c("ART")).concat([0, 0, 0, 0])
	t = Mp4.read(moov_with(good.concat(broken)))
	t.clean.title == Known("Kept") and t.clean.artist == Missing and t.warnings.len() == 1
}

# Signed integers, a 64-bit box size, and a moov with no udta.
expect Mp4.integer([0xFF, 0xFE], True) == Num({ neg: True, mag: 2 })
expect Mp4.integer([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF], True) == Num({ neg: True, mag: 1 })
expect Mp4.integer([0xFF], False) == Num({ neg: False, mag: 255 })
expect {
	b = [0, 0, 0, 1].concat("free".to_utf8()).concat([0, 0, 0, 0, 0, 0, 0, 20]).concat([7, 7, 7, 7])
	Mp4.boxes(b, 0, b.len(), "test").boxes == [{ kind: "free", start: 0, body: 16, end: 20 }]
}
expect Mp4.read(box("moov".to_utf8(), box("mvhd".to_utf8(), []))).warnings == ["no udta box: the file holds no iTunes tags"]
expect Mp4.read([]).frames == []
expect Mp4.read(box("moov".to_utf8(), [0xFF, 0xFF])).warnings != []

# Text that is all NULs reads as empty, and each cover carries its own format.
expect {
	items =
		box("gspu".to_utf8(), data_box(1, [0, 0, 0]))
			.concat(box("covr".to_utf8(), data_box(13, [0xFF, 0xD8]).concat(data_box(14, [0x89, 0x50, 0x4E, 0x47]))))
	t = Mp4.read(moov_with(items))
	t.frames.map(|f| f.flags) == [["utf-8"], ["jpeg"], ["png"]]
		and t.frames.map(|f| f.body).get(0) == Ok(Text([Model.plain("")]))
}

# A tempo stored as a number is checked like one stored as text: 20 to 999
# BPM is Known, outside that range Invalid, and 0 is no tempo.
expect {
	bpm = |tmpo| Mp4.read(moov_with(box("tmpo".to_utf8(), data_box(21, tmpo)))).clean.bpm
	bpm([0, 120]) == Known(12000) and bpm([0, 19]) == Invalid("19") and bpm([0x03, 0xE8]) == Invalid("1000") and bpm([0, 0]) == Missing
}

# A text item over Model.max_text bytes is not decoded: its frame says it is
# too big, with the encoding its data type declares, and the clean field it
# would give is TooBig.
expect {
	n = Model.max_text + 1
	t = Mp4.read(moov_with(box(c("nam"), data_box(1, List.repeat('a', n))).concat(box(c("ART"), data_box(1, "Someone".to_utf8())))))
	t.frames.map(|f| (f.body, f.encoding)).first() == Ok((TooBig({ size: n, unsync: NotUnsynchronized }), Known(Utf8)))
		and t.clean.title == TooBig(n)
		and t.clean.artist == Known("Someone")
}
