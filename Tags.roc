## Reads one tag region of any kind into a typed tag, picking the reader by
## the region's magic, and writes tags out as JSON for the host.

import Ape
import Bytes
import Flac
import Id3
import JsonOut
import Lyrics3
import Model
import Mp4
import Names

Tags :: [].{

	## The JSON for one tag region.
	parse : List(U8) -> Str
	parse = |bytes| Tags.to_json(Tags.read(bytes))

	## The image bytes of the region's front cover, or of its first picture
	## when none is marked front cover; empty when it holds no picture.
	cover : List(U8) -> List(U8)
	cover = |bytes| {
		images = Tags.read(bytes).frames.keep_oks(Model.picture_of).keep_if(|p| !p.data.is_empty())
		front = images.find_first(|p| p.kind == Model.front_cover)
		match front {
			Ok(p) => p.data
			Err(_) => images.first().map_ok(|p| p.data) ?? []
		}
	}

	## The typed tag for one tag region.
	read : List(U8) -> Model.Tag
	read = |bytes| {
		# An APE tag without a header starts with its first item; its footer ends the region.
		n = bytes.len()
		if n >= Ape.block.size and Ape.magic_at(bytes, n - Ape.block.size) and !Ape.magic_at(bytes, 0) return Tags.repair_utf8(Ape.read(bytes))
		Tags.read_magic(bytes)
	}

	## A tag with UTF-8 encoded twice undone in its text frames and clean
	## text fields, each repair recorded on its value. ID3 does this while
	## decoding, since its frames say which encoding they used; APE and FLAC
	## text is always UTF-8 and MP4 text UTF-8 or UTF-16BE, so the check runs
	## here.
	repair_utf8 : Model.Tag -> Model.Tag
	repair_utf8 = |t| {
		frame_fixed = |f| match f.body {
			Text(values) => { ..f, body: Text(values.map(|v| Tags.undo_double_utf8(v, f.encoding))) }
			Comment(n) => { ..f, body: Comment({ ..n, text: Tags.undo_double_utf8(n.text, f.encoding) }) }
			Lyrics(n) => { ..f, body: Lyrics({ ..n, text: Tags.undo_double_utf8(n.text, f.encoding) }) }
			_ => f
		}
		field = |fld| match fld {
			Known(v) => match Bytes.undo_double_utf8(v) {
				Ok(fixed) => Fixed({ value: fixed, raw: v, how: DoubleEncodedUtf8 })
				Err(_) => fld
			}
			_ => fld
		}
		c = t.clean
		{
			..t,
			frames: t.frames.map(frame_fixed),
			clean: {
				..c,
				title: field(c.title),
				artist: field(c.artist),
				album: field(c.album),
				album_artist: field(c.album_artist),
				comment: field(c.comment),
				composer: field(c.composer),
				grouping: field(c.grouping),
				work: field(c.work),
				movement_name: field(c.movement_name),
			},
		}
	}

	## A text value with UTF-8 encoded twice undone, the repair recorded.
	undo_double_utf8 : Model.TextValue, Model.Opt(Model.TextEncoding) -> Model.TextValue
	undo_double_utf8 = |v, encoding| match Bytes.undo_double_utf8(v.text) {
		Ok(fixed) => { text: fixed, repair: Known({ stored: v.text, bytes: Tags.stored_bytes(v.text, encoding), how: DoubleEncodedUtf8 }) }
		Err(_) => v
	}

	## The bytes that text in the frame's encoding was read from. Only text
	## whose every character is below 0x100 is undone, read from valid UTF-8
	## or UTF-16BE, so each character was stored as its UTF-8 or as one
	## 16-bit unit.
	stored_bytes : Str, Model.Opt(Model.TextEncoding) -> List(U8)
	stored_bytes = |text, encoding| match (encoding, Bytes.latin1_bytes(text)) {
		(Known(Utf16Be), Ok(units)) => units.join_map(|x| [0, x])
		_ => text.to_utf8()
	}

	## The typed tag for a region, picked by the magic it starts with.
	read_magic : List(U8) -> Model.Tag
	read_magic = |bytes| match bytes {
		_ if bytes.starts_with(Id3.id3_magic) or bytes.starts_with(Id3.tag_magic) => Id3.read(bytes)
		_ if Ape.magic_at(bytes, 0) => Tags.repair_utf8(Ape.read(bytes))
		_ if bytes.starts_with(Lyrics3.begin_magic) => Lyrics3.read(bytes)
		_ if bytes.starts_with(Flac.magic) => Tags.repair_utf8(Flac.read(bytes))
		# An MP4 box's type follows its 4-byte size.
		_ if bytes.sublist({ start: 4, len: 4 }) == Mp4.moov_type => Tags.repair_utf8(Mp4.read(bytes))
		_ => Model.unknown(bytes, "region does not start with a tag this reader knows")
	}

	# JSON

	to_json : Model.Tag -> Str
	to_json = |t| JsonOut.obj([
		("kind", JsonOut.str(Tags.kind_name(t.kind))),
		("version", JsonOut.str(Tags.kind_version(t.kind))),
		("size", JsonOut.num(t.size)),
		("flags", JsonOut.strs(t.flags)),
		("warnings", JsonOut.strs(t.warnings)),
		("clean", Tags.clean_json(t.clean)),
		("frames", JsonOut.arr(t.frames.map(Tags.frame_json))),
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
			("offset", JsonOut.num(f.offset)),
			("size", JsonOut.num(f.size)),
			("flags", JsonOut.strs(f.flags)),
			("warnings", JsonOut.strs(f.warnings)),
		]
		(kind, fields) = Tags.body_pairs(f.body)
		encoding = match f.encoding {
			Known(e) => [("encoding", JsonOut.str(Model.encoding_name(e)))]
			Missing => []
		}
		JsonOut.obj(base.append(("type", JsonOut.str(kind))).concat(encoding).concat(fields))
	}

	## One text value: its text, and when it was repaired, the declared
	## reading, the stored bytes in hex and the fix.
	value_json : Model.TextValue -> Str
	value_json = |v| {
		repair = match v.repair {
			Known(r) => [("stored", JsonOut.str(r.stored)), ("bytes", JsonOut.str(Bytes.hex_all(r.bytes))), ("fix", JsonOut.str(Model.fix_name(r.how)))]
			Missing => []
		}
		JsonOut.obj([("text", JsonOut.str(v.text))].concat(repair))
	}

	## A JSON array of text values.
	values_json : List(Model.TextValue) -> Str
	values_json = |values| JsonOut.arr(values.map(Tags.value_json))

	## A body's type name, as the JSON writes it, and its fields.
	body_pairs : Model.Body -> (Str, List((Str, Str)))
	body_pairs = |body| match body {
		Text(vs) => ("text", [("values", Tags.values_json(vs))])
		UserText({ desc, values }) => ("user-text", [("desc", JsonOut.str(desc)), ("values", Tags.values_json(values))])
		Comment(n) => ("comment", [("lang", JsonOut.str(n.lang)), ("desc", JsonOut.str(n.desc)), ("values", Tags.values_json([n.text]))])
		Lyrics(n) => ("lyrics", [("lang", JsonOut.str(n.lang)), ("desc", JsonOut.str(n.desc)), ("values", Tags.values_json([n.text]))])
		Picture(p) => (
			"picture",
			[
				("mime", JsonOut.str(p.mime)),
				("picture_type", JsonOut.num(p.kind.to_u64())),
				("picture_name", JsonOut.str(Names.picture(p.kind))),
				("desc", JsonOut.str(p.desc)),
				("data_size", JsonOut.num(p.size)),
			].concat(match p.after {
				Known(a) => [("after_image", JsonOut.obj([("size", JsonOut.num(a.size)), ("frames", JsonOut.strs(a.frames))]))]
				Missing => []
			}),
		)
		Url(u) => ("url", [("url", JsonOut.str(u))])
		UserUrl({ desc, url }) => ("user-url", [("desc", JsonOut.str(desc)), ("url", JsonOut.str(url))])
		Popularimeter(p) => ("popularimeter", [("email", JsonOut.str(p.email)), ("rating", JsonOut.num(p.rating.to_u64())), ("count", JsonOut.num(p.count))])
		Owned(o) => ("owned", [("owner", JsonOut.str(o.owner)), ("data_size", JsonOut.num(o.size)), ("preview", JsonOut.str(o.preview))])
		Object(o) => ("object", [("mime", JsonOut.str(o.mime)), ("file", JsonOut.str(o.file)), ("desc", JsonOut.str(o.desc)), ("data_size", JsonOut.num(o.size))])
		Field(v) => ("field", [("values", Tags.values_json([v]))])
		Compressed({ decompressed, data }) => (
			"compressed",
			[("data_size", JsonOut.num(data.len())), ("data_base64", JsonOut.str(Bytes.base64(data)))]
				.concat(match decompressed {
					Known(n) => [("decompressed_size", JsonOut.num(n))]
					Missing => []
				}),
		)
		Traktor({ size, analysis }) => ("traktor", [("owner", JsonOut.str("TRAKTOR4")), ("data_size", JsonOut.num(size)), ("traktor", Tags.traktor_json(analysis))])
		Encrypted => ("encrypted", [])
		Unknown({ preview }) => ("unknown", [("preview", JsonOut.str(preview))])
		TooBig({ size, unsync }) => ("too-big", [("data_size", JsonOut.num(size)), ("unsynchronized", JsonOut.str(Model.unsync_name(unsync)))])
	}

	## Traktor's analysis: what Traktor wrote of it, the cue points, loops and
	## grid markers always, as lists that may be empty. Times are in
	## milliseconds and hot cue slots count from 0, both as stored.
	traktor_json : Model.TraktorAnalysis -> Str
	traktor_json = |a| {
		known = |key, o, f| match o {
			Known(v) => [(key, f(v))]
			Missing => []
		}
		hotcue = |h| known("hotcue", h, JsonOut.num)
		millis = |m| Model.Millis.to_str(m)
		cue = |c| JsonOut.obj([("name", JsonOut.str(c.name)), ("kind", JsonOut.str(Model.cue_kind_name(c.kind))), ("start_ms", millis(c.start))].concat(hotcue(c.hotcue)))
		loop = |l| JsonOut.obj([("name", JsonOut.str(l.name)), ("start_ms", millis(l.start)), ("length_ms", millis(l.length))].concat(hotcue(l.hotcue)))
		marker = |g| JsonOut.obj([("name", JsonOut.str(g.name)), ("start_ms", millis(g.start))].concat(hotcue(g.hotcue)))
		JsonOut.obj(
			known("version", a.version, |v| v.to_str())
				.concat(known("analyzed", a.analyzed, |d| JsonOut.str(Model.Date.to_str(d))))
				.concat(known("bpm", a.bpm, Model.Bpm.to_str))
				.concat(known("bpm_quality", a.bpm_quality, |q| JsonOut.num(q.value().to_u64())))
				.concat(known("key", a.key, |k| JsonOut.str(Model.MusicalKey.name(k))))
				.concat(known("camelot", a.key, |k| JsonOut.str(Model.MusicalKey.camelot(k))))
				.concat([("cues", JsonOut.arr(a.cues.map(cue))), ("loops", JsonOut.arr(a.loops.map(loop))), ("grid", JsonOut.arr(a.grid.map(marker)))]),
		)
	}

	## An optional value passed through a function.
	map_opt : Model.Opt(a), (a -> b) -> Model.Opt(b)
	map_opt = |o, f| match o {
		Known(v) => Known(f(v))
		Missing => Missing
	}

	## What a field's judgment adds to the JSON: a fix with the raw text and
	## how, the raw text of an invalid value, the size of a frame too big to
	## read, or nothing.
	judged : Model.Field(a) -> [Repaired(Str, Str), Unusable(Str), Oversized(U64), Fine]
	judged = |f| match f {
		Fixed({ raw, how, .. }) => Repaired(raw, Model.fix_name(how))
		Invalid(raw) => Unusable(raw)
		TooBig(size) => Oversized(size)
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
		pairs = s("title", Model.usable(c.title))
			.concat(s("artist", Model.usable(c.artist)))
			.concat(s("album", Model.usable(c.album)))
			.concat(s("album_artist", Model.usable(c.album_artist)))
			.concat(n("track", Model.number_of(c.track)))
			.concat(n("track_total", Model.total_of(c.track)))
			.concat(n("disc", Model.number_of(c.disc)))
			.concat(n("disc_total", Model.total_of(c.disc)))
			.concat(s("date", Model.date_text(c)))
			.concat(n("year", Model.clean_year(c)))
			.concat(if (c.genres.is_empty()) [] else [("genres", JsonOut.strs(c.genres))])
			.concat(s("comment", Model.usable(c.comment)))
			.concat(s("bpm", Model.usable(c.bpm) |> Tags.map_opt(Model.tempo_text)))
			.concat(s("key", Model.usable(c.key) |> Tags.map_opt(Model.MusicalKey.name)))
			.concat(s("camelot", Model.usable(c.key) |> Tags.map_opt(Model.MusicalKey.camelot)))
			.concat(n("energy", Model.usable(c.energy) |> Tags.map_opt(|e| e.to_u64())))
			.concat(if (c.dj_data.is_empty()) [] else [("dj_data", JsonOut.strs(c.dj_data))])
			.concat(
				match c.traktor {
					Known(a) => [("traktor", Tags.traktor_json(a))]
					Missing => []
				},
			)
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
			.concat(s("composer", Model.usable(c.composer)))
			.concat(s("grouping", Model.usable(c.grouping)))
			.concat(s("work", Model.usable(c.work)))
			.concat(s("movement_name", Model.usable(c.movement_name)))
			.concat(n("movement", Model.number_of(c.movement)))
			.concat(n("movement_total", Model.total_of(c.movement)))
			.concat(if (c.pictures == 0) [] else [("pictures", JsonOut.num(c.pictures))])
			.concat(if (c.lyrics) [("lyrics", JsonOut.bool(True))] else [])
		verdicts = [("date", Tags.judged(c.date)), ("track", Tags.judged(c.track)), ("disc", Tags.judged(c.disc)), ("bpm", Tags.judged(c.bpm)), ("key", Tags.judged(c.key)), ("energy", Tags.judged(c.energy)), ("title", Tags.judged(c.title)), ("artist", Tags.judged(c.artist)), ("album", Tags.judged(c.album)), ("album_artist", Tags.judged(c.album_artist)), ("composer", Tags.judged(c.composer)), ("grouping", Tags.judged(c.grouping)), ("work", Tags.judged(c.work)), ("movement_name", Tags.judged(c.movement_name)), ("movement", Tags.judged(c.movement)), ("comment", Tags.judged(c.comment))]
		fixed = verdicts.keep_oks(|(name, j)| match j { Repaired(raw, how) => Ok(JsonOut.obj([("field", JsonOut.str(name)), ("raw", JsonOut.str(raw)), ("how", JsonOut.str(how))])), _ => Err(None) })
		invalid = verdicts.keep_oks(|(name, j)| match j { Unusable(raw) => Ok(JsonOut.obj([("field", JsonOut.str(name)), ("raw", JsonOut.str(raw))])), _ => Err(None) })
		too_big = verdicts.keep_oks(|(name, j)| match j { Oversized(size) => Ok(JsonOut.obj([("field", JsonOut.str(name)), ("size", JsonOut.num(size))])), _ => Err(None) })
		JsonOut.obj(
			pairs
				.concat(if (fixed.is_empty()) [] else [("fixed", JsonOut.arr(fixed))])
				.concat(if (invalid.is_empty()) [] else [("invalid", JsonOut.arr(invalid))])
				.concat(if (too_big.is_empty()) [] else [("too_big", JsonOut.arr(too_big))]),
		)
	}
}
expect {
	frame = |id, body| id.to_utf8().concat([0, 0, body.len().to_u8_wrap()]).concat(body)
	frames =
		frame("TT2", [0].concat("Old Title".to_utf8()))
			.concat(frame("TP1", [0].concat("Old Artist".to_utf8())))
			.concat(frame("PIC", [0].concat("JPG".to_utf8()).concat([3, 0, 9, 9])))
	tag = [0x49, 0x44, 0x33, 2, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	t = Tags.read(tag)
	pic = (t.frames.get(2) ?? { id: "", offset: 0, size: 0, flags: [], warnings: [], encoding: Missing, body: Encrypted })
	t.kind == Id3v2({ major: 2, revision: 0 })
		and t.clean.title == Known("Old Title")
		and t.clean.artist == Known("Old Artist")
		and pic.body == Picture({ mime: "JPG", kind: 3, desc: "", size: 2, data: [9, 9], after: Missing })
		and Tags.cover(tag) == [9, 9]
}

expect Tags.parse([]).starts_with("{\"kind\":\"unknown\"")

expect {
	item = |key, value| [value.count_utf8_bytes().to_u8_wrap(), 0, 0, 0, 0, 0, 0, 0].concat(key.to_utf8()).concat([0]).concat(value.to_utf8())
	items = item("Title", "Footer Only")
	size = items.len() + 32
	footer = "APETAGEX".to_utf8().concat([0xD0, 0x07, 0, 0, size.to_u8_wrap(), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0]).concat(List.repeat(0, 8))
	t = Tags.read(items.concat(footer))
	t.kind == Ape(V2) and t.clean.title == Known("Footer Only")
}

expect {
	frame = |id, body| id.to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	frames = frame("TDRC", [0].concat("2006 / 2016".to_utf8()))
	t = Tags.read([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames))
	t.clean.date == Invalid("2006 / 2016") and Tags.parse([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)).contains("\"invalid\":[{\"field\":\"date\",\"raw\":\"2006 / 2016\"}]")
}

# A repaired field's value is in the clean record, and `fixed` names its raw
# text and the repair.
expect {
	json = Tags.clean_json({ ..Model.empty_clean, bpm: Fixed({ value: 12800, raw: "128 BPM\u(0)", how: UnitRemoved }) })
	json == "{\"bpm\":\"128\",\"fixed\":[{\"field\":\"bpm\",\"raw\":\"128 BPM\\u0000\",\"how\":\"unit-removed\"}]}"
}

# Double-encoded UTF-8 in FLAC text is undone, in the frame and the clean title.
expect {
	comment = "TITLE=Para\u(c3)\u(ad)so".to_utf8()
	vc = [7, 0, 0, 0].concat("vendor1".to_utf8()).concat([1, 0, 0, 0]).concat([comment.len().to_u8_wrap(), 0, 0, 0]).concat(comment)
	block = [0x84, 0, 0, vc.len().to_u8_wrap()].concat(vc)
	t = Tags.read("fLaC".to_utf8().concat(block))
	t.clean.title == Fixed({ value: "Para\u(ed)so", raw: "Para\u(c3)\u(ad)so", how: DoubleEncodedUtf8 })
		and t.frames.map(|f| f.body).get(1) == Ok(Text([{ text: "Para\u(ed)so", repair: Known({ stored: "Para\u(c3)\u(ad)so", bytes: [0x50, 0x61, 0x72, 0x61, 0xC3, 0x83, 0xC2, 0xAD, 0x73, 0x6F], how: DoubleEncodedUtf8 }) }]))
}

# A text frame's JSON names its encoding after its type; a frame with no
# encoding names none.
expect {
	text = Tags.frame_json({ id: "TPE1", offset: 10, size: 4, flags: [], warnings: [], encoding: Known(Utf16Be), body: Text([Model.plain("a")]) })
	url = Tags.frame_json({ id: "WOAR", offset: 24, size: 4, flags: [], warnings: [], encoding: Missing, body: Url("u") })
	text == "{\"id\":\"TPE1\",\"offset\":10,\"size\":4,\"flags\":[],\"warnings\":[],\"type\":\"text\",\"encoding\":\"utf-16be\",\"values\":[{\"text\":\"a\"}]}"
		and url == "{\"id\":\"WOAR\",\"offset\":24,\"size\":4,\"flags\":[],\"warnings\":[],\"type\":\"url\",\"url\":\"u\"}"
}

# UTF-8 encoded twice in MP4 UTF-16 text keeps the 16-bit units it was stored
# as: "\u(c3)\u(a9)" is 00 C3 00 A9.
expect {
	be32 = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())
	box = |kind, body| be32(body.len() + 8).concat(kind).concat(body)
	item = box([0xA9, 0x6E, 0x61, 0x6D], box("data".to_utf8(), [0, 0, 0, 2, 0, 0, 0, 0, 0, 0x63, 0, 0xC3, 0, 0xA9]))
	meta = box("meta".to_utf8(), [0, 0, 0, 0].concat(box("hdlr".to_utf8(), List.repeat(0, 25))).concat(box("ilst".to_utf8(), item)))
	t = Tags.read(box("moov".to_utf8(), box("udta".to_utf8(), meta)))
	t.frames.map(|f| f.body) == [Text([{ text: "c\u(e9)", repair: Known({ stored: "c\u(c3)\u(a9)", bytes: [0, 0x63, 0, 0xC3, 0, 0xA9], how: DoubleEncodedUtf8 }) }])]
}

# A repaired value's JSON holds its text, the declared reading, the stored
# bytes in hex and the fix; a plain value holds only its text.
expect {
	repaired = { text: "S\u(f8)", repair: Known({ stored: "S\u(c3)\u(b8)", bytes: [0x53, 0xC3, 0xB8], how: Utf8AsLatin1 }) }
	Tags.values_json([Model.plain("a"), repaired]) == "[{\"text\":\"a\"},{\"text\":\"S\u(f8)\",\"stored\":\"S\u(c3)\u(b8)\",\"bytes\":\"53c3b8\",\"fix\":\"utf8-as-latin1\"}]"
}

# A TRAKTOR4 PRIV frame is decoded, on the frame and in the clean record; one
# that can't be read stays an owned frame with a warning saying why.
expect {
	le = |n| [n % 256, n // 256, 0, 0].map(|x| x.to_u8_wrap())
	chunk = |stored_id, kids, payload| stored_id.to_utf8().concat(le(payload.len())).concat(le(kids)).concat(payload)
	leaves = chunk("MPBH", 0, [0, 0, 0, 0x43]).concat(chunk("YEKM", 0, [21, 0, 0, 0]))
	good = chunk("DMRT", 1, chunk("ATAD", 2, leaves))
	priv = |data| {
		body = "TRAKTOR4".to_utf8().append(0).concat(data)
		"PRIV".to_utf8().concat([0, 0, 0, body.len().to_u8_wrap(), 0, 0]).concat(body)
	}
	tag = |frames| [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, frames.len().to_u8_wrap()].concat(frames)
	analysis = "{\"bpm\":128,\"key\":\"Am\",\"camelot\":\"8A\",\"cues\":[],\"loops\":[],\"grid\":[]}"
	read = Tags.parse(tag(priv(good)))
	broken = Tags.parse(tag(priv(good.drop_last(1))))
	read.contains("\"dj_data\":[\"Traktor\"],\"traktor\":${analysis}")
		and read.contains("\"warnings\":[],\"type\":\"traktor\",\"owner\":\"TRAKTOR4\",\"data_size\":${good.len().to_str()},\"traktor\":${analysis}}")
		and broken.contains("\"warnings\":[\"Traktor data could not be read: chunk \\\"TRMD\\\" says 44 bytes, more than its parent holds\"],\"type\":\"owned\",\"owner\":\"TRAKTOR4\"")
		and broken.contains("\"dj_data\":[\"Traktor\"]}")
}

# A repaired comment is listed among the clean record's repairs.
expect {
	json = Tags.clean_json({ ..Model.empty_clean, comment: Fixed({ value: "Caf\u(e9)", raw: "Caf\u(c3)\u(a9)", how: Utf8AsLatin1 }) })
	json.contains("{\"field\":\"comment\",\"raw\":\"Caf\u(c3)\u(a9)\",\"how\":\"utf8-as-latin1\"}")
}

# A frame too big to read says so in the JSON, with its size and how it is
# stored, and the clean record lists the fields it would give.
expect {
	frame = Tags.frame_json({ id: "TIT2", offset: 20, size: 9, flags: [], warnings: [], encoding: Known(Latin1), body: TooBig({ size: 9, unsync: TagUnsynchronized }) })
	clean = Tags.clean_json({ ..Model.empty_clean, title: TooBig(9), comment: TooBig(7) })
	frame == "{\"id\":\"TIT2\",\"offset\":20,\"size\":9,\"flags\":[],\"warnings\":[],\"type\":\"too-big\",\"encoding\":\"latin-1\",\"data_size\":9,\"unsynchronized\":\"tag\"}"
		and clean == "{\"too_big\":[{\"field\":\"title\",\"size\":9},{\"field\":\"comment\",\"size\":7}]}"
}
