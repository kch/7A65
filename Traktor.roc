## Reads the analysis Traktor keeps in an MP3, in an ID3v2 PRIV frame owned
## by TRAKTOR4.
##
## The frame's data, after the owner, is a tree of chunks. Each chunk is a
## 12-byte header and its payload: the chunk's four-letter ID with its bytes
## reversed, so TRMD is stored as "DMRT"; the payload's size as a
## little-endian 32-bit number; and the number of child chunks, likewise. A
## chunk with children holds them one after another. The root, TRMD, holds
## " HDR" (CHKS, FMOD, VRSN) and DATA, whose leaves are the analysis. Zero
## bytes of padding may follow the root.
##
## The layout and every field read here follow CDB's `traktor/trmd`
## decoder, which was checked against the collection.nml Traktor wrote for
## the same files. Leaves this reader has no use for are walked but not
## read: CHKS, the track's own tags, the fingerprint, the cover thumbnail,
## the waveform, the transients and the loudness. Nothing trusts a size or a
## count: each is checked against the bytes that hold it, and any damage
## anywhere in the tree makes the whole reading an error.

import Bytes
import Model

Traktor :: [].{

	## Why Traktor data couldn't be read.
	Damage : [
		ChunkCutShort,
		ChunkPastParent({ id : Str, size : U64 }),
		TooDeep,
		TooManyChildren({ id : Str, count : U64, size : U64 }),
		NotTrmd(Str),
		WrongSize({ id : Str, size : U64 }),
		TextCutShort(U64),
		CuesCutShort,
		TooManyCues({ count : U64, size : U64 }),
		CueCutShort,
		BytesAfterCues(U64),
		NotATempo(Str),
		NotAQuality(Str),
		NotAKey(I32),
		NotADate({ year : U64, month : U64, day : U64 }),
		NotAPosition(Str),
		NotAHotcue(I32),
	]

	## A chunk below the root: its path from the root, such as "DATA/HBPM",
	## and its payload, which for a chunk with children holds them.
	Found : { path : Str, payload : List(U8) }

	## The analysis in a TRAKTOR4 PRIV frame's data, the owner left out.
	decode : List(U8) -> Try(Model.TraktorAnalysis, Damage)
	decode = |bytes| {
		root = Traktor.chunk(bytes, 0, bytes.len(), 0)?
		if root.id != "TRMD" return Err(NotTrmd(root.id))
		at = |path| root.below.keep_if(|c| c.path == path)
		version = Traktor.last(at(" HDR/VRSN"), Traktor.int)?
		analyzed = Traktor.last(at(" HDR/FMOD"), Traktor.date_of)?
		bpm = Traktor.last(at("DATA/HBPM"), Traktor.tempo_of)?
		bpm_quality = Traktor.last(at("DATA/BPMQ"), Traktor.quality_of)?
		key = Traktor.last(at("DATA/MKEY"), Traktor.key_of)?
		cues = Traktor.last(at("DATA/CUEP"), |c| Traktor.cues_of(c.payload))?
		all = match cues {
			Known(list) => list
			Missing => []
		}
		Ok({
			version,
			analyzed: Traktor.flat(analyzed),
			bpm: Traktor.flat(bpm),
			bpm_quality,
			key,
			cues: all.keep_oks(Traktor.cue_point),
			loops: all.keep_oks(Traktor.loop),
			grid: all.keep_oks(Traktor.marker),
		})
	}

	## What the damage was, for a warning.
	why : Damage -> Str
	why = |damage| match damage {
		ChunkCutShort => "a chunk is cut short"
		ChunkPastParent({ id, size }) => "chunk \"${id}\" says ${size.to_str()} bytes, more than its parent holds"
		TooDeep => "chunks nested more than ${Traktor.max_depth.to_str()} deep"
		TooManyChildren({ id, count, size }) => "chunk \"${id}\" says ${count.to_str()} children in ${size.to_str()} bytes"
		NotTrmd(id) => "it starts with chunk \"${id}\", not TRMD"
		WrongSize({ id, size }) => "${id} has ${size.to_str()} bytes, not ${Traktor.word_len.to_str()}"
		TextCutShort(n) => "a text of ${n.to_str()} characters is cut short"
		CuesCutShort => "CUEP is cut short"
		TooManyCues({ count, size }) => "CUEP says ${count.to_str()} cues in ${size.to_str()} bytes"
		CueCutShort => "a cue is cut short"
		BytesAfterCues(n) => "CUEP has ${n.to_str()} bytes after its cues"
		NotATempo(raw) => "the tempo ${raw} is not a tempo"
		NotAQuality(raw) => "the tempo quality ${raw} is not from 0 to 1"
		NotAKey(n) => "the key ${n.to_str()} is not from 0 to ${Traktor.last_key.to_str()}"
		NotADate({ year, month, day }) => "the analysis date ${year.to_str()}-${month.to_str()}-${day.to_str()} is not a date"
		NotAPosition(raw) => "a cue at ${raw} ms is not at a time"
		NotAHotcue(n) => "a cue's hot cue slot ${n.to_str()} is below -1"
	}

	# The tree of chunks

	## The size of a chunk's header.
	header : U64
	header = 12

	## The deepest a chunk with children may sit; the root is at 0.
	max_depth : U64
	max_depth = 8

	## The length of a number in a leaf, and of a count.
	word_len : U64
	word_len = 4

	## The chunk at `start`, which must end by `limit`: its ID, where it ends,
	## and every chunk below it with its path from it. Recursion is bounded by
	## `max_depth`.
	chunk : List(U8), U64, U64, U64 -> Try({ id : Str, end : U64, below : List(Found) }, Damage)
	chunk = |bytes, start, limit, depth| {
		if Bytes.sat_sub(limit, start) < Traktor.header return Err(ChunkCutShort)
		id = Bytes.latin1([3, 2, 1, 0].map(|k| Bytes.byte(bytes, start + k)))
		size = Bytes.le32(bytes, start + 4)
		count = Bytes.le32(bytes, start + 8)
		body = start + Traktor.header
		if size > limit - body return Err(ChunkPastParent({ id, size }))
		end = body + size
		if count == 0 return Ok({ id, end, below: [] })
		if depth >= Traktor.max_depth return Err(TooDeep)
		if count > size // Traktor.header return Err(TooManyChildren({ id, count, size }))
		var $pos = body
		var $left = count
		var $below = []
		while $left > 0 {
			child = Traktor.chunk(bytes, $pos, end, depth + 1)?
			found = { path: child.id, payload: bytes.sublist({ start: $pos + Traktor.header, len: child.end - $pos - Traktor.header }) }
			$below = $below.append(found).concat(child.below.map(|c| { ..c, path: "${child.id}/${c.path}" }))
			$pos = child.end
			$left = $left - 1
		}
		Ok({ id, end, below: $below })
	}

	## Each chunk read, the last one's value kept, as Traktor's own reading
	## lets a later chunk override an earlier one; damage in any is an error.
	last : List(Found), (Found -> Try(a, Damage)) -> Try(Model.Opt(a), Damage)
	last = |chunks, read| chunks.fold_try(Missing, |_, c| read(c).map_ok(|v| Known(v)))

	## An optional optional value, flattened.
	flat : Model.Opt(Model.Opt(a)) -> Model.Opt(a)
	flat = |o| match o {
		Known(Known(v)) => Known(v)
		_ => Missing
	}

	# Leaves

	## The 32-bit little-endian number a 4-byte leaf holds.
	word : Found -> Try(U32, Damage)
	word = |c| {
		if c.payload.len() != Traktor.word_len return Err(WrongSize({ id: Traktor.leaf_id(c.path), size: c.payload.len() }))
		Ok(Bytes.le32(c.payload, 0).to_u32_wrap())
	}

	## The last part of a chunk's path: its own ID.
	leaf_id : Str -> Str
	leaf_id = |path| match path.split_first("/") {
		Ok({ after, .. }) => after
		Err(_) => path
	}

	int : Found -> Try(I32, Damage)
	int = |c| Traktor.word(c).map_ok(|w| w.to_i32_wrap())

	float : Found -> Try(F32, Damage)
	float = |c| Traktor.word(c).map_ok(F32.from_bits)

	## HBPM: Missing at 0, which Traktor writes when it found no tempo.
	tempo_of : Found -> Try(Model.Opt(Model.Bpm), Damage)
	tempo_of = |c| {
		x = Traktor.float(c)?
		if x.is_zero() return Ok(Missing)
		match Model.Bpm.from(x) {
			Ok(bpm) => Ok(Known(bpm))
			Err(_) => Err(NotATempo(x.to_str()))
		}
	}

	## BPMQ: a float from 0 to 1, kept as a percentage.
	quality_of : Found -> Try(Model.Percentage, Damage)
	quality_of = |c| {
		x = Traktor.float(c)?
		in_range = F64.is_finite(x.to_f64()) and x >= 0 and x <= 1
		percent = if (in_range) (x.to_f64() * 100).round_to_u8_try() ?? 255 else 255
		Model.Percentage.from(percent).map_err(|_| NotAQuality(x.to_str()))
	}

	## The highest number MKEY holds.
	last_key : I32
	last_key = 23

	## MKEY: 0 to 11 for C to B major, 12 to 23 for C to B minor.
	key_of : Found -> Try(Model.MusicalKey, Damage)
	key_of = |c| {
		n = Traktor.int(c)?
		if n < 0 or n > Traktor.last_key return Err(NotAKey(n))
		Model.MusicalKey.from_pitch((n % 12).to_u8_wrap(), n >= 12).map_err(|_| NotAKey(n))
	}

	## FMOD: a day, a month and a 2-byte little-endian year. Missing when the
	## year is 0, which holds no date.
	date_of : Found -> Try(Model.Opt(Model.Date), Damage)
	date_of = |c| {
		_ = Traktor.word(c)?
		day = Bytes.byte(c.payload, 0).to_u64()
		month = Bytes.byte(c.payload, 1).to_u64()
		year = Bytes.le16(c.payload, 2)
		if year == 0 return Ok(Missing)
		match Model.Date.from_day(year, month, day) {
			Ok(d) => Ok(Known(d))
			Err(_) => Err(NotADate({ year, month, day }))
		}
	}

	# Cues

	## One cue as stored, before it is sorted by kind.
	Stored : { name : Str, kind : I32, start : Model.Millis, length : Model.Millis, hotcue : Model.Opt(U64) }

	## The size of a cue with an empty name: the field that is always 1, the
	## name's length, DISPL_ORDER and TYPE, START and LEN, REPEATS and HOTCUE.
	min_cue : U64
	min_cue = 4 + 4 + 4 + 4 + 8 + 8 + 4 + 4

	## The size of a cue's fields after its name.
	cue_tail : U64
	cue_tail = Traktor.min_cue - 8

	## Where each field read sits in a cue's fields after its name.
	cue_fields : { kind : U64, start : U64, length : U64, hotcue : U64 }
	cue_fields = { kind: 4, start: 8, length: 16, hotcue: 28 }

	## The TYPE of a grid marker and of a loop.
	grid_type : I32
	grid_type = 4

	loop_type : I32
	loop_type = 5

	## CUEP: a 32-bit count and then each cue. The cues must fill the payload.
	cues_of : List(U8) -> Try(List(Stored), Damage)
	cues_of = |b| {
		if b.len() < Traktor.word_len return Err(CuesCutShort)
		count = Bytes.le32(b, 0)
		if count > (b.len() - Traktor.word_len) // Traktor.min_cue return Err(TooManyCues({ count, size: b.len() - Traktor.word_len }))
		var $pos = Traktor.word_len
		var $left = count
		var $out = []
		while $left > 0 {
			if b.len() - $pos < Traktor.min_cue return Err(CueCutShort)
			name = Traktor.text(b, $pos + 4)?
			at = $pos + 4 + name.size
			if Bytes.sat_sub(b.len(), at) < Traktor.cue_tail return Err(CueCutShort)
			$out = $out.append(Traktor.stored_cue(b, at, name.text)?)
			$pos = at + Traktor.cue_tail
			$left = $left - 1
		}
		if $pos != b.len() return Err(BytesAfterCues(b.len() - $pos))
		Ok($out)
	}

	## A cue's fields after its name, starting at `at`: DISPL_ORDER (unused),
	## TYPE, START, LEN, REPEATS (unused) and HOTCUE, which is -1 for none.
	stored_cue : List(U8), U64, Str -> Try(Stored, Damage)
	stored_cue = |b, at, name| {
		i32_at = |offset| Bytes.le32(b, at + offset).to_u32_wrap().to_i32_wrap()
		millis_at = |offset| {
			x = F64.from_bits(Bytes.le64(b, at + offset))
			Model.Millis.from(x).map_err(|_| NotAPosition(x.to_str()))
		}
		hot = i32_at(Traktor.cue_fields.hotcue)
		hotcue = match hot {
			_ if hot >= 0 => Known(hot.to_u64_wrap())
			_ if hot == -1 => Missing
			_ => return Err(NotAHotcue(hot))
		}
		Ok({ name, kind: i32_at(Traktor.cue_fields.kind), start: millis_at(Traktor.cue_fields.start)?, length: millis_at(Traktor.cue_fields.length)?, hotcue })
	}

	## Text at `at`: a 32-bit count of UTF-16 code units, then the units,
	## little-endian; and how many bytes it takes.
	text : List(U8), U64 -> Try({ text : Str, size : U64 }, Damage)
	text = |b, at| {
		room = Bytes.sat_sub(b.len(), at)
		if room < 4 return Err(TextCutShort(0))
		units = Bytes.le32(b, at)
		if units > (room - 4) // 2 return Err(TextCutShort(units))
		Ok({ text: Str.from_utf16_le_lossy(b.sublist({ start: at + 4, len: units * 2 })), size: 4 + units * 2 })
	}

	## A cue point: TYPE 0 is a plain cue, 1 a fade-in, 2 a fade-out, 3 the
	## load point; 4 and 5 are grid markers and loops, and other numbers are
	## kept as they are.
	cue_point : Stored -> Try(Model.TraktorCue, [NotACuePoint])
	cue_point = |c| {
		kind = match c.kind {
			0 => Cue
			1 => FadeIn
			2 => FadeOut
			3 => Load
			n if n == Traktor.grid_type or n == Traktor.loop_type => return Err(NotACuePoint)
			n => Other(n)
		}
		Ok({ name: c.name, kind, start: c.start, hotcue: c.hotcue })
	}

	## A loop, TYPE 5.
	loop : Stored -> Try(Model.TraktorLoop, [NotALoop])
	loop = |c| if (c.kind == Traktor.loop_type) Ok({ name: c.name, start: c.start, length: c.length, hotcue: c.hotcue }) else Err(NotALoop)

	## A grid marker, TYPE 4.
	marker : Stored -> Try(Model.TraktorMarker, [NotAMarker])
	marker = |c| if (c.kind == Traktor.grid_type) Ok({ name: c.name, start: c.start, hotcue: c.hotcue }) else Err(NotAMarker)
}

# Test fixtures. IDs are written as stored, bytes reversed: "DMRT" is TRMD.

le32 : U64 -> List(U8)
le32 = |n| [n % 256, (n // 256) % 256, (n // 65536) % 256, (n // 16777216) % 256].map(|x| x.to_u8_wrap())

le64 : U64 -> List(U8)
le64 = |n| le32(n % 4294967296).concat(le32(n // 4294967296))

## The numbers from 0 up to `n`, `n` left out.
upto : U64 -> List(U64)
upto = |n| List.repeat(0, n).map_with_index(|_, i| i)

## A chunk with no children.
leaf : Str, List(U8) -> List(U8)
leaf = |stored_id, payload| stored_id.to_utf8().concat(le32(payload.len())).concat(le32(0)).concat(payload)

## A chunk holding `kids`.
node : Str, List(List(U8)) -> List(U8)
node = |stored_id, kids| {
	payload = kids.join()
	stored_id.to_utf8().concat(le32(payload.len())).concat(le32(kids.len())).concat(payload)
}

f32_bytes : F32 -> List(U8)
f32_bytes = |x| le32(x.to_bits().to_u64())

i32_bytes : I32 -> List(U8)
i32_bytes = |n| le32(n.to_u32_wrap().to_u64())

## Text as Traktor stores it: a count of UTF-16 units, then the units.
utf16 : List(U16) -> List(U8)
utf16 = |units| le32(units.len()).concat(units.join_map(|u| [(u % 256).to_u8_wrap(), (u // 256).to_u8_wrap()]))

## One cue as CUEP stores it.
cue : List(U16), I32, F64, F64, I32 -> List(U8)
cue = |name, kind, start, length, hotcue|
	le32(1)
		.concat(utf16(name))
		.concat(i32_bytes(0))
		.concat(i32_bytes(kind))
		.concat(le64(start.to_bits()))
		.concat(le64(length.to_bits()))
		.concat(i32_bytes(-1))
		.concat(i32_bytes(hotcue))

## CUEP holding `stored` cues.
cuep : List(List(U8)) -> List(U8)
cuep = |stored| leaf("PEUC", le32(stored.len()).concat(stored.join()))

## A TRMD root with one DATA chunk holding `leaves`.
data_root : List(List(U8)) -> List(U8)
data_root = |leaves| node("DMRT", [node("ATAD", leaves)])

## "AutoGrid" as UTF-16 units.
auto_grid : List(U16)
auto_grid = "AutoGrid".to_utf8().map(|x| x.to_u16())

sample : List(U8)
sample =
	node(
		"DMRT",
		[
			node("RDH ", [leaf("SKHC", [1, 2, 3, 4]), leaf("DOMF", [9, 8, 0xE0, 0x07]), leaf("NSRV", i32_bytes(7))]),
			node(
				"ATAD",
				[
					leaf("MPBH", f32_bytes(124.75)),
					leaf("QMPB", f32_bytes(1)),
					leaf("YEKM", i32_bytes(14)),
					node("PRTS", [leaf("XXXX", [1, 2, 3])]),
					cuep([
						cue(auto_grid, 4, 129.479, 0, 0),
						cue([0x44, 0x72, 0x6F, 0x70, 0x20, 0x266B], 5, 39451.4947, 3840.0307, 3),
						cue([0x6E, 0x2E, 0x6E, 0x2E], 0, 62210.615, 0, -1),
						cue([], 3, 0, 0, -1),
					]),
				],
			),
		],
	).concat(List.repeat(0, 64))

## An analysis as one line of text, so a test reads in one comparison:
## hot cue slots as stored, "-" for what is Missing.
summary : Model.TraktorAnalysis -> Str
summary = |a| {
	opt = |o, f| match o {
		Known(v) => f(v)
		Missing => "-"
	}
	hot = |h| opt(h, |n| n.to_str())
	cues = a.cues.map(|c| "${Model.cue_kind_name(c.kind)} ${c.name} ${Model.Millis.to_str(c.start)} ${hot(c.hotcue)}")
	loops = a.loops.map(|l| "loop ${l.name} ${Model.Millis.to_str(l.start)}+${Model.Millis.to_str(l.length)} ${hot(l.hotcue)}")
	grid = a.grid.map(|g| "grid ${g.name} ${Model.Millis.to_str(g.start)} ${hot(g.hotcue)}")
	head = [
		opt(a.version, |v| "v${v.to_str()}"),
		opt(a.analyzed, Model.Date.to_str),
		opt(a.bpm, Model.Bpm.to_str),
		opt(a.bpm_quality, |q| "${q.value().to_str()}%"),
		opt(a.key, Model.MusicalKey.name),
	]
	Str.join_with(head.concat(cues).concat(loops).concat(grid), " | ")
}

## The damage reading `bytes` meets, or Ok.
damage : List(U8) -> Str
damage = |bytes| match Traktor.decode(bytes) {
	Ok(_) => "ok"
	Err(d) => Traktor.why(d)
}

## Every field of the sample, cues split by kind.
expect Traktor.decode(sample).map_ok(summary) == Ok("v7 | 2016-08-09 | 124.75 | 100% | Dm | cue n.n. 62210.615 - | load  0 - | loop Drop \u(266B) 39451.4947+3840.0307 3 | grid AutoGrid 129.479 0")

## Fields Traktor didn't write are Missing, and a tempo of 0 is no tempo.
expect Traktor.decode(data_root([leaf("MPBH", f32_bytes(0))])).map_ok(summary) == Ok("- | - | - | - | -")

## A year of 0 is no date; an impossible day is damage.
expect Traktor.decode(node("DMRT", [node("RDH ", [leaf("DOMF", [0, 0, 0, 0])])])).map_ok(summary) == Ok("- | - | - | - | -")
expect damage(node("DMRT", [node("RDH ", [leaf("DOMF", [31, 2, 0xE0, 0x07])])])) == "the analysis date 2016-2-31 is not a date"

## A later chunk overrides an earlier one, as in Traktor's own reading.
expect Traktor.decode(node("DMRT", [node("ATAD", [leaf("YEKM", i32_bytes(0))]), node("ATAD", [leaf("YEKM", i32_bytes(21))])])).map_ok(summary) == Ok("- | - | - | - | Am")

## Values no Traktor writes are damage, not guesses.
expect damage(data_root([leaf("YEKM", i32_bytes(24))])) == "the key 24 is not from 0 to 23"
expect damage(data_root([leaf("MPBH", f32_bytes(-3))])) == "the tempo -3 is not a tempo"
expect damage(data_root([leaf("MPBH", le32(0x7FC00000))])).starts_with("the tempo ")
expect damage(data_root([leaf("QMPB", f32_bytes(1.5))])) == "the tempo quality 1.5 is not from 0 to 1"
expect damage(data_root([cuep([cue(auto_grid, 4, F64.from_bits(0x7FF0000000000000), 0, 0)])])).starts_with("a cue at ")
expect damage(data_root([cuep([cue(auto_grid, 4, 0, 0, -2)])])) == "a cue's hot cue slot -2 is below -1"

## A cue type no known layout defines is kept as a cue point.
expect Traktor.decode(data_root([cuep([cue([], 9, 1, 0, -1)])])).map_ok(summary) == Ok("- | - | - | - | - | type-9  1 -")

## An unpaired UTF-16 surrogate in a name reads as a replacement character.
expect Traktor.decode(data_root([cuep([cue([0xD800, 0x41], 0, 1, 0, -1)])])).map_ok(summary) == Ok("- | - | - | - | - | cue \u(FFFD)A 1 -")

## Damaged and hostile trees are errors, never crashes.
expect damage([]) == "a chunk is cut short"
expect damage(sample.take_first(100)) != "ok"
expect sample.len() > 100 and upto(sample.len()).all(|n| damage(sample.take_first(n)) != "ok" or n >= sample.len() - 64)
expect damage(leaf("XMRT", [1])) == "it starts with chunk \"TRMX\", not TRMD"
expect damage("DMRT".to_utf8().concat([0xFF, 0xFF, 0xFF, 0x7F]).concat(le32(0))) == "chunk \"TRMD\" says 2147483647 bytes, more than its parent holds"
expect damage("DMRT".to_utf8().concat(le32(12)).concat(le32(2)).concat(List.repeat(0, 12))) == "chunk \"TRMD\" says 2 children in 12 bytes"
expect damage("DMRT".to_utf8().concat(le32(0xFFFFFFFF)).concat(le32(0xFFFFFFFF))) == "chunk \"TRMD\" says 4294967295 bytes, more than its parent holds"
expect damage(node("DMRT", [upto(20).fold(leaf("FAEL", [1]), |inner, _| node("TSEN", [inner]))])) == "chunks nested more than 8 deep"
expect damage(data_root([leaf("MPBH", [1, 2])])) == "HBPM has 2 bytes, not 4"
expect damage(data_root([leaf("PEUC", [1])])) == "CUEP is cut short"
expect damage(data_root([leaf("PEUC", le32(1000))])) == "CUEP says 1000 cues in 0 bytes"
expect damage(data_root([leaf("PEUC", le32(0xFFFFFFFF).concat(List.repeat(0, 80)))])) == "CUEP says 4294967295 cues in 80 bytes"
## Bytes after a chunk's children are left alone, as padding after the root is.
expect damage(data_root([cuep([cue(auto_grid, 4, 0, 0, 0)]).concat([0])])) == "ok"
expect damage(data_root([leaf("PEUC", le32(1).concat(cue(auto_grid, 4, 0, 0, 0)).concat([0]))])) == "CUEP has 1 bytes after its cues"
expect damage(data_root([leaf("PEUC", le32(1).concat(cue(auto_grid, 4, 0, 0, 0)).drop_last(1))])) == "a cue is cut short"
expect damage(data_root([leaf("PEUC", le32(1).concat(le32(1)).concat(le32(0xFF)).concat(List.repeat(0, 40)))])) == "a text of 255 characters is cut short"
## A name whose units leave an odd byte over before the cue's fields.
expect damage(data_root([leaf("PEUC", le32(1).concat(le32(1)).concat(le32(2)).concat(List.repeat(0x41, 5)).concat(List.repeat(0, 32)))])) == "CUEP has 1 bytes after its cues"
expect upto(64).all(|n| damage(List.repeat(n.to_u8_wrap() * 4 + 3, n * 7)) != "ok")
