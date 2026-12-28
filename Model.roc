import Bytes

## The tag model every reader shares: what one tag region holds, as raw
## frames and as a clean record. These are plain aliases, so a tag built in
## one module matches by its bare tags in another.
Model :: [].{
	# Basics: optional values, checked fields and how a repair is named.

	## A value a tag may or may not hold.
	Opt(a) : [Missing, Known(a)]

	## Known with an Ok's value, Missing for an Err.
	opt : Try(a, e) -> Opt(a)
	opt = |t| match t {
		Ok(v) => Known(v)
		Err(_) => Missing
	}

	## A clean field, judged: absent, present and valid, repaired into a valid
	## value from the raw text (saying how), present but not usable, or in a
	## frame too big to read, with the frame's size.
	Field(a) : [Missing, Known(a), Fixed({ value : a, raw : Str, how : Fix }), Invalid(Str), TooBig(U64)]

	## The text a clean field is read from: none, the text, or the size of a
	## frame too big to read.
	Source : [Missing, Known(Str), TooBig(U64)]

	## The most bytes of text one frame is read from. A frame of text past it
	## is not decoded, so a huge value can't blow up the output: its body says
	## it is too big, with its size, and a consumer reads it from the file.
	max_text : U64
	max_text = 1048576

	## Picture types, numbered as in an ID3v2 APIC frame (ID3v2.3 section 4.15),
	## which every format's pictures are given.
	other_picture : U32
	other_picture = 0

	front_cover : U32
	front_cover = 3

	back_cover : U32
	back_cover = 4

	## The years a date may name.
	first_year : U64
	first_year = 1860

	last_year : U64
	last_year = 2100

	## The slowest and fastest tempo read from text, in hundredths of a BPM.
	min_tempo : U64
	min_tempo = 2000

	max_tempo : U64
	max_tempo = 99900

	## How a frame's bytes are stored unsynchronized, which a consumer reading
	## them from the file has to undo: not at all, by the whole tag, or by the
	## frame itself.
	Unsync : [NotUnsynchronized, TagUnsynchronized, FrameUnsynchronized]

	## The JSON name of how a frame is stored unsynchronized.
	unsync_name : Unsync -> Str
	unsync_name = |u| match u {
		NotUnsynchronized => "no"
		TagUnsynchronized => "tag"
		FrameUnsynchronized => "frame"
	}

	## How a clean value was repaired from what the tag held.
	Fix : [
		Windows1252AsLatin1,
		Utf8AsLatin1,
		DoubleEncodedUtf8,
		Utf8InId3v23,
		Utf16WithoutBom,
		UnitRemoved,
	]

	## The JSON name of a fix.
	fix_name : Fix -> Str
	fix_name = |fix| match fix {
		Windows1252AsLatin1 => "windows-1252-as-latin1"
		Utf8AsLatin1 => "utf8-as-latin1"
		DoubleEncodedUtf8 => "double-encoded-utf8"
		Utf8InId3v23 => "utf8-in-id3v2.3"
		Utf16WithoutBom => "utf16-without-bom"
		UnitRemoved => "unit-removed"
	}

	## A repair made while reading one text value: the text the fix started
	## from, which is the tag's declared encoding's reading of it except where
	## a reader says otherwise, the bytes the tag stores, and how it was fixed.
	Repair : { stored : Str, bytes : List(U8), how : Fix }

	## One text value as read, with its repair when reading it took one.
	TextValue : { text : Str, repair : Opt(Repair) }

	## A text value that needed no repair.
	plain : Str -> TextValue
	plain = |value| { text: value, repair: Missing }

	## The text of each value.
	texts_of : List(TextValue) -> List(Str)
	texts_of = |values| values.map(|v| v.text)

	## The repairs among the values, in order.
	repairs : List(TextValue) -> List(Repair)
	repairs = |values|
		values.keep_oks(
			|v| match v.repair {
				Known(r) => Ok(r)
				Missing => Err(Unrepaired)
			},
		)

	## The text encoding a format declares: in each text frame for ID3v2, by
	## data type for MP4, once for the whole format elsewhere.
	TextEncoding : [Latin1, Utf16, Utf16Be, Utf8]

	## The JSON name of a text encoding.
	encoding_name : TextEncoding -> Str
	encoding_name = |encoding| match encoding {
		Latin1 => "latin-1"
		Utf16 => "utf-16"
		Utf16Be => "utf-16be"
		Utf8 => "utf-8"
	}

	# The tag as read: its kind, its frames as stored.

	## One tag region, as read.
	Tag : {
		kind : Kind,
		size : U64,
		flags : List(Str),
		warnings : List(Str),
		frames : List(Frame),
		clean : Clean,
	}

	## Which kind of tag a region is, carrying only the facts that kind has.
	## An ID3v1 tag is version 1.1 when its comment's last byte is a track.
	Kind : [
		Id3v2({ major : U8, revision : U8 }),
		Id3v1({ track : Bool }),
		EnhancedTag,
		Ape([V1, V2, Other(U64)]),
		Lyrics3([V1, V2]),
		Flac,
		Mp4,
		Unknown,
	]

	## One frame of an ID3v2 tag, or one field of a fixed-layout tag. A frame
	## that could not be read keeps its ID and size, with warnings saying why.
	## Its offset, from the start of the tag region, is where the bytes its
	## size counts begin in the region as stored. A frame of text values has
	## the encoding its format declares for them; other frames have none.
	Frame : { id : Str, offset : U64, size : U64, flags : List(Str), warnings : List(Str), encoding : Opt(TextEncoding), body : Body }

	## What a frame holds, by what its ID says it is.
	Body : [
		Text(List(TextValue)),
		UserText({ desc : Str, values : List(TextValue) }),
		Comment(Note),
		Lyrics(Note),
		Picture(Picture),
		Url(Str),
		UserUrl({ desc : Str, url : Str }),
		Popularimeter({ email : Str, rating : U8, count : U64 }),
		Owned({ owner : Str, size : U64, preview : Str }),
		Object({ mime : Str, file : Str, desc : Str, size : U64 }),
		Field(TextValue),
		## A frame stored zlib-compressed, kept as stored for whoever wants to
		## inflate it, with the size it declares once decompressed.
		Compressed({ decompressed : Opt(U64), data : List(U8) }),
		## A TRAKTOR4 PRIV frame whose data was read: the data's size, owner
		## left out, and the analysis it holds.
		Traktor({ size : U64, analysis : TraktorAnalysis }),
		Encrypted,
		Unknown({ preview : Str }),
		## A frame of text over Model.max_text bytes, not decoded: the size of
		## its text and how it is stored.
		TooBig({ size : U64, unsync : Unsync }),
	]

	## A comment or lyrics: language, description, text.
	Note : { lang : Str, desc : Str, text : TextValue }

	# The clean record: one tag's values, checked, and the types they use.

	## The tag's fields in one shape, whatever kind of tag it came from. The
	## year and the star count are derived (from the date and the rating), so
	## they can never disagree with what they come from.
	Clean : {
		title : Field(Str),
		artist : Field(Str),
		album : Field(Str),
		album_artist : Field(Str),
		track : Field(Position),
		disc : Field(Position),
		date : Field(Date),
		genres : List(Str),
		comment : Field(Str),
		bpm : Field(U64),
		key : Field(MusicalKey),
		energy : Field(U8),
		## The DJ apps that stored their own data in the file: "Traktor", "Serato".
		dj_data : List(Str),
		## Traktor's analysis, from the first TRAKTOR4 frame that could be read.
		traktor : Opt(TraktorAnalysis),
		compilation : Opt(Bool),
		rating : Opt(Rating),
		composer : Field(Str),
		grouping : Field(Str),
		## Classical works, as iTunes 12.5 and later tag them: the work, and the
		## movement's name and position within the work.
		work : Field(Str),
		movement_name : Field(Str),
		movement : Field(Position),
		pictures : U64,
		lyrics : Bool,
	}

	## A track or disc position. Either half can be missing on its own:
	## "3", "3/12" and "/12" all turn up.
	Position : { number : Opt(U64), total : Opt(U64) }

	## A rating on the scale its tag uses: an ID3 popularimeter byte (0-255),
	## stars (0-5), or a percentage. Stars derive from any of them. Star
	## counts and percentages are checked when built, so none is out of range.
	Rating : [Popm(U8), Stars(StarCount), Percent(Percentage)]

	## A star count, 0 to 5.
	StarCount :: U8.{
		from : U8 -> Try(StarCount, [OutOfRange])
		from = |n| if (n <= 5) Ok(StarCount.(n)) else Err(OutOfRange)

		count : StarCount -> U8
		count = |StarCount.(n)| n

		is_eq : StarCount, StarCount -> Bool
		is_eq = |StarCount.(a), StarCount.(b)| a == b
	}

	## A percentage, 0 to 100.
	Percentage :: U8.{
		from : U8 -> Try(Percentage, [OutOfRange])
		from = |n| if (n <= 100) Ok(Percentage.(n)) else Err(OutOfRange)

		value : Percentage -> U8
		value = |Percentage.(n)| n

		is_eq : Percentage, Percentage -> Bool
		is_eq = |Percentage.(a), Percentage.(b)| a == b
	}

	## A calendar date, only as precise as the tag gives it: a year, a month,
	## a day, or a day with a time. Built only by `parse`, which checks every
	## part, so the day exists, the month is 1 to 12, and so on. Years run
	## 1860 to 2100: outside that a "year" is a typo, not a recording date.
	Date :: [Year(U64), Month(U64, U64), Day(U64, U64, U64), Time(U64, U64, U64, U64, U64, Opt(U64))].{
		## Reads "2004", "2004-03", "2004-03-30", "2004-03-30T07:00" or
		## "2004-03-30T07:00:00", each with an optional trailing "Z".
		parse : Str -> Try(Date, [InvalidDate])
		parse = |raw| {
			b = raw.trim().to_utf8()
			core = if (b.ends_with(['Z'])) b.drop_last(1) else b
			(day_part, time_part) = match core.split_first('T') {
				Ok({ before, after }) => (before, Known(after))
				Err(_) => (core, Missing)
			}
			parts = day_part.split_on('-')
			# No part of a date has more than four digits, which keeps digits_value
			# within a U64.
			if parts.any(|p| p.is_empty() or p.len() > 4 or !p.all(Bytes.is_digit)) return Err(InvalidDate)
			lens = parts.map(List.len)
			v = parts.map(Date.digits_value)
			y = v.get(0) ?? 0
			if lens.get(0) != Ok(4) or y < Model.first_year or y > Model.last_year return Err(InvalidDate)
			m = v.get(1) ?? 0
			d = v.get(2) ?? 0
			match (lens, time_part) {
				([4], Missing) => Ok(Date.Year(y))
				([4, 2], Missing) if m >= 1 and m <= 12 => Ok(Date.Month(y, m))
				([4, 2, 2], Missing) if m >= 1 and m <= 12 and d >= 1 and d <= Date.days_in(y, m) => Ok(Date.Day(y, m, d))
				([4, 2, 2], Known(t)) if m >= 1 and m <= 12 and d >= 1 and d <= Date.days_in(y, m) => Date.with_time(y, m, d, t)
				_ => Err(InvalidDate)
			}
		}

		## The day `d` of month `m` in year `y`, checked as `parse` checks it.
		from_day : U64, U64, U64 -> Try(Date, [InvalidDate])
		from_day = |y, m, d| {
			if y < Model.first_year or y > Model.last_year or m < 1 or m > 12 or d < 1 or d > Date.days_in(y, m) return Err(InvalidDate)
			Ok(Date.Day(y, m, d))
		}

		## The date with a time of "HH:MM" or "HH:MM:SS".
		with_time : U64, U64, U64, List(U8) -> Try(Date, [InvalidDate])
		with_time = |y, m, d, t| {
			fields = t.split_on(':')
			if fields.any(|f| f.len() != 2 or !f.all(Bytes.is_digit)) return Err(InvalidDate)
			n = fields.map(Date.digits_value)
			h = n.get(0) ?? 99
			mi = n.get(1) ?? 99
			if h > 23 or mi > 59 return Err(InvalidDate)
			match n {
				[_, _] => Ok(Date.Time(y, m, d, h, mi, Missing))
				[_, _, sec] if sec <= 59 => Ok(Date.Time(y, m, d, h, mi, Known(sec)))
				_ => Err(InvalidDate)
			}
		}

		## A run of ASCII digits as a number; four digits at most reach here.
		digits_value : List(U8) -> U64
		digits_value = |b| b.fold(0, |acc, x| acc * 10 + (x - '0').to_u64())

		days_in : U64, U64 -> U64
		days_in = |y, m| match m {
			2 => if (y % 4 == 0 and (y % 100 != 0 or y % 400 == 0)) 29 else 28
			4 | 6 | 9 | 11 => 30
			_ => 31
		}

		year : Date -> U64
		year = |found| match found {
			Year(y) | Month(y, _) | Day(y, _, _) | Time(y, _, _, _, _, _) => y
		}

		## The date as ISO 8601 text, at its own precision.
		to_str : Date -> Str
		to_str = |found| {
			two = |n| if (n < 10) "0${n.to_str()}" else n.to_str()
			match found {
				Year(y) => y.to_str()
				Month(y, m) => "${y.to_str()}-${two(m)}"
				Day(y, m, d) => "${y.to_str()}-${two(m)}-${two(d)}"
				Time(y, m, d, h, mi, sec) => {
					tail = match sec {
						Known(s) => ":${two(s)}"
						Missing => ""
					}
					"${y.to_str()}-${two(m)}-${two(d)}T${two(h)}:${two(mi)}${tail}"
				}
			}
		}

		is_eq : Date, Date -> Bool
		is_eq = |a, b| Date.to_str(a) == Date.to_str(b)
	}

	## A musical key: its tonic as a pitch class (C is 0, C# 1, up to B 11)
	## and its mode. Built only by `parse`, so the tonic is always 0 to 11.
	MusicalKey :: { tonic : U8, minor : Bool }.{
		## Reads Open Key ("1m" to "12m", "1d" to "12d"), Camelot ("1A" to
		## "12B") and standard names ("Am", "C#m", "Ebm", "F# minor", "Bb").
		parse : Str -> Try(MusicalKey, [NotAKey])
		parse = |raw| {
			s = raw.trim().to_utf8()
			match s {
				[.. as digits, last] if !digits.is_empty() and digits.all(Bytes.is_digit) => {
					n = Model.decimal(digits) ? |_| NotAKey
					if n < 1 or n > 12 return Err(NotAKey)
					match last {
						'm' | 'M' => Ok(MusicalKey.from_open(n, True))
						'd' | 'D' => Ok(MusicalKey.from_open(n, False))
						'A' | 'a' => Ok(MusicalKey.from_open((n + 4) % 12 + 1, True))
						'B' | 'b' => Ok(MusicalKey.from_open((n + 4) % 12 + 1, False))
						_ => Err(NotAKey)
					}
				}
				[letter, .. as rest] => {
					base : Try(U8, [NotAKey])
					base = match letter {
						'C' | 'c' => Ok(0)
						'D' | 'd' => Ok(2)
						'E' | 'e' => Ok(4)
						'F' | 'f' => Ok(5)
						'G' | 'g' => Ok(7)
						'A' | 'a' => Ok(9)
						'B' | 'b' => Ok(11)
						_ => Err(NotAKey)
					}
					tonic = base?
					shifted : (U8, List(U8))
					shifted = match rest {
						['#', .. as m] => (1, m)
						['b', .. as m] => (11, m)
						_ => (0, rest)
					}
					(shift, mode) = shifted
					mode_text = Str.from_utf8_lossy(mode).trim().with_ascii_lowercased()
					if mode_text != "" and mode_text != "m" and mode_text != "min" and mode_text != "minor" and mode_text != "maj" and mode_text != "major" return Err(NotAKey)
					minor = mode_text == "m" or mode_text == "min" or mode_text == "minor"
					Ok(MusicalKey.{ tonic: (tonic + shift) % 12, minor })
				}
				_ => Err(NotAKey)
			}
		}

		## The key on `tonic`, a pitch class from 0 (C) to 11 (B), in the mode given.
		from_pitch : U8, Bool -> Try(MusicalKey, [NotAKey])
		from_pitch = |tonic, minor| if (tonic <= 11) Ok(MusicalKey.{ tonic, minor }) else Err(NotAKey)

		## Open Key steps by fifths from 1d (C major) and 1m (A minor).
		from_open : U64, Bool -> MusicalKey
		from_open = |n, minor| {
			major_tonic = (7 * (n - 1)) % 12
			tonic = if (minor) (major_tonic + 9) % 12 else major_tonic
			MusicalKey.{ tonic: tonic.to_u8_wrap(), minor }
		}

		## The key's Open Key number, 1 to 12.
		open_number : MusicalKey -> U64
		open_number = |MusicalKey.{ tonic, minor }| {
			major_tonic = if (minor) (tonic.to_u64() + 3) % 12 else tonic.to_u64()
			(7 * major_tonic) % 12 + 1
		}

		## The key in Camelot notation, as DJ software shows it: "8A" for A minor.
		camelot : MusicalKey -> Str
		camelot = |k| {
			n = (MusicalKey.open_number(k) + 6) % 12 + 1
			"${n.to_str()}${if (MusicalKey.is_minor(k)) "A" else "B"}"
		}

		## The key's usual name: "Am", "F#m", "Bb".
		name : MusicalKey -> Str
		name = |MusicalKey.{ tonic, minor }| {
			majors = ["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"]
			minors = ["Cm", "C#m", "Dm", "Ebm", "Em", "Fm", "F#m", "Gm", "G#m", "Am", "Bbm", "Bm"]
			(if (minor) minors else majors).get(tonic.to_u64()) ?? ""
		}

		is_minor : MusicalKey -> Bool
		is_minor = |MusicalKey.{ minor, .. }| minor

		is_eq : MusicalKey, MusicalKey -> Bool
		is_eq = |a, b| MusicalKey.name(a) == MusicalKey.name(b)
	}

	# Traktor's analysis, as it keeps it in a TRAKTOR4 PRIV frame.

	## What Traktor's analysis says of a track. A value Traktor didn't write is
	## Missing. Its cues come split by kind: cue points, loops, and the grid
	## markers that anchor the beat grid, each list in stored order.
	TraktorAnalysis : {
		## The version of the data's layout, such as 3, 4 or 7.
		version : Opt(I32),
		## The day Traktor wrote the data.
		analyzed : Opt(Date),
		bpm : Opt(Bpm),
		## How sure Traktor is of the tempo.
		bpm_quality : Opt(Percentage),
		key : Opt(MusicalKey),
		cues : List(TraktorCue),
		loops : List(TraktorLoop),
		grid : List(TraktorMarker),
	}

	## A cue point. A hot cue's slot counts from 0, as stored; Traktor's own
	## screens count from 1.
	TraktorCue : { name : Str, kind : CueKind, start : Millis, hotcue : Opt(U64) }

	## What a cue point marks; Other holds a type number Traktor's known
	## layouts don't define.
	CueKind : [Cue, FadeIn, FadeOut, Load, Other(I32)]

	## A loop: where it starts and how long it runs.
	TraktorLoop : { name : Str, start : Millis, length : Millis, hotcue : Opt(U64) }

	## A beat grid marker: a downbeat, from which the grid runs at the tempo.
	TraktorMarker : { name : Str, start : Millis, hotcue : Opt(U64) }

	## The JSON name of a cue point's kind.
	cue_kind_name : CueKind -> Str
	cue_kind_name = |kind| match kind {
		Cue => "cue"
		FadeIn => "fade-in"
		FadeOut => "fade-out"
		Load => "load"
		Other(n) => "type-${n.to_str()}"
	}

	## A tempo in beats per minute, a 32-bit float as Traktor stores it. Built
	## only by `from`, which takes finite values above 0.
	Bpm :: F32.{
		from : F32 -> Try(Bpm, [NotATempo])
		from = |x| if (F64.is_finite(x.to_f64()) and x > 0) Ok(Bpm.(x)) else Err(NotATempo)

		value : Bpm -> F32
		value = |Bpm.(x)| x

		## The shortest decimal text that reads back as the same 32-bit float.
		to_str : Bpm -> Str
		to_str = |Bpm.(x)| x.to_str()

		## The tempo rounded to hundredths, as a whole number of them.
		in_hundredths : Bpm -> U64
		in_hundredths = |Bpm.(x)| (x.to_f64() * 100).round_to_u64_try() ?? 0

		is_eq : Bpm, Bpm -> Bool
		is_eq = |Bpm.(a), Bpm.(b)| a.to_bits() == b.to_bits()
	}

	## A time in a track in milliseconds, a 64-bit float as Traktor stores it,
	## below 0 for a grid marker before the audio starts. Built only by `from`,
	## which takes finite values.
	Millis :: F64.{
		from : F64 -> Try(Millis, [NotFinite])
		from = |x| if (x.is_finite()) Ok(Millis.(x)) else Err(NotFinite)

		value : Millis -> F64
		value = |Millis.(x)| x

		## The shortest decimal text that reads back as the same 64-bit float.
		to_str : Millis -> Str
		to_str = |Millis.(x)| x.to_str()

		is_eq : Millis, Millis -> Bool
		is_eq = |Millis.(a), Millis.(b)| a.to_bits() == b.to_bits()
	}

	## A clean record with nothing in it.
	empty_clean : Clean
	empty_clean = {
		title: Missing,
		artist: Missing,
		album: Missing,
		album_artist: Missing,
		track: Missing,
		disc: Missing,
		date: Missing,
		genres: [],
		comment: Missing,
		bpm: Missing,
		key: Missing,
		energy: Missing,
		dj_data: [],
		traktor: Missing,
		compilation: Missing,
		rating: Missing,
		composer: Missing,
		grouping: Missing,
		work: Missing,
		movement_name: Missing,
		movement: Missing,
		pictures: 0,
		lyrics: False,
	}

	# Reading clean values from a tag's text.

	## Text with surrounding spaces dropped, or Missing when nothing is left.
	text : Str -> Opt(Str)
	text = |s| if (s.trim() == "") Missing else Known(s.trim())

	## A number from text, ignoring surrounding spaces.
	number : Str -> Opt(U64)
	number = |s| match U64.from_str(s.trim()) {
		Ok(n) => Known(n)
		Err(_) => Missing
	}

	## "1" or "0" as yes or no; anything else is not set.
	flag : Source -> Opt(Bool)
	flag = |t| match t {
		Known(v) if v.trim() == "1" => Known(True)
		Known(v) if v.trim() == "0" => Known(False)
		_ => Missing
	}

	## An optional value as a field: Known or Missing.
	field_of : Opt(a) -> Field(a)
	field_of = |o| match o {
		Known(v) => Known(v)
		Missing => Missing
	}

	## A field's usable value: Known, or the value a fix produced.
	usable : Field(a) -> Opt(a)
	usable = |f| match f {
		Known(v) => Known(v)
		Fixed({ value: v, .. }) => Known(v)
		_ => Missing
	}

	## A run of ASCII digits as a number; Err when it holds anything else, is
	## empty, or is too large for a U64.
	decimal : List(U8) -> Try(U64, [NotDecimal])
	decimal = |b| {
		if b.is_empty() or !b.all(Bytes.is_digit) return Err(NotDecimal)
		U64.from_str(Str.from_utf8_lossy(b)).map_err(|_| NotDecimal)
	}

	## A track or disc position from text: "3", "3/12" or "/12". Each half
	## is digits or empty, and 0 counts as unset. Anything else, such as a
	## vinyl side "A1" or "3/x", is Invalid with the text.
	position : Source -> Field(Position)
	position = |t| match t {
		Missing => Missing
		TooBig(size) => TooBig(size)
		Known(raw) if raw.trim() == "" => Missing
		Known(raw) => {
			s = raw.trim()
			(a, b) = match s.split_first("/") {
				Ok({ before, after }) => (before.trim(), after.trim())
				Err(_) => (s, "")
			}
			match (Model.part(a), Model.part(b)) {
				(Ok(n), Ok(total)) => Model.position_of(n, total)
				_ => Invalid(s)
			}
		}
	}

	## One half of a position: empty or 0 is unset, digits are a number,
	## anything else is an error.
	part : Str -> Try(Opt(U64), [NotDigits])
	part = |s| {
		if s == "" return Ok(Missing)
		if !s.to_utf8().all(Bytes.is_digit) return Err(NotDigits)
		match U64.from_str(s) {
			Ok(0) => Ok(Missing)
			Ok(n) => Ok(Known(n))
			Err(_) => Err(NotDigits)
		}
	}

	## A position field from its two halves: Missing when both are unset.
	position_of : Opt(U64), Opt(U64) -> Field(Position)
	position_of = |n, total| match (n, total) {
		(Missing, Missing) => Missing
		_ => Known({ number: n, total })
	}

	## A position field's number, when it has a usable one.
	number_of : Field(Position) -> Opt(U64)
	number_of = |f| match Model.usable(f) {
		Known(p) => p.number
		Missing => Missing
	}

	## A position field's total, when it has a usable one.
	total_of : Field(Position) -> Opt(U64)
	total_of = |f| match Model.usable(f) {
		Known(p) => p.total
		Missing => Missing
	}

	## A date field from a tag's text: Known when it parses, Invalid with the
	## text when it doesn't, Missing when there is none.
	date_from : Source -> Field(Date)
	date_from = |raw| match raw {
		Missing => Missing
		TooBig(size) => TooBig(size)
		Known(t) if t.trim() == "" => Missing
		Known(t) => match Date.parse(t) {
			Ok(found) => Known(found)
			Err(_) => Invalid(t.trim())
		}
	}

	## The clean record's date as text, for output.
	date_text : Clean -> Opt(Str)
	date_text = |c| match Model.usable(c.date) {
		Known(found) => Known(Date.to_str(found))
		Missing => Missing
	}

	## The year of a clean record's date.
	clean_year : Clean -> Opt(U64)
	clean_year = |c| match Model.usable(c.date) {
		Known(found) => Known(Date.year(found))
		Missing => Missing
	}

	## A key field from tag text.
	key_from : Source -> Field(MusicalKey)
	key_from = |raw| match raw {
		Missing => Missing
		TooBig(size) => TooBig(size)
		Known(t) if t.trim() == "" => Missing
		Known(t) => match MusicalKey.parse(t) {
			Ok(k) => Known(k)
			Err(_) => Invalid(t.trim())
		}
	}

	## A tempo field from tag text, in hundredths of a beat per minute, 20 to
	## 999 BPM. "128", "127.5" and "128.00" read as they are; a trailing
	## "BPM" is removed, and that counts as a fix.
	tempo_from : Source -> Field(U64)
	tempo_from = |raw| match raw {
		Missing => Missing
		TooBig(size) => TooBig(size)
		Known(t) if t.trim() == "" => Missing
		Known(t) => {
			s = t.trim()
			lower = s.with_ascii_lowercased()
			bare = if (lower.ends_with("bpm")) Str.from_utf8_lossy(s.to_utf8().drop_last(3)).trim() else s
			match Model.hundredths(bare) {
				Ok(n) if n >= Model.min_tempo and n <= Model.max_tempo => if (bare == s) Known(n) else Fixed({ value: n, raw: s, how: UnitRemoved })
				_ => Invalid(s)
			}
		}
	}

	## A decimal number with at most two decimals, in hundredths.
	hundredths : Str -> Try(U64, [NotANumber])
	hundredths = |s| {
		(whole, frac) = match s.split_first(".") {
			Ok({ before, after }) => (before, after)
			Err(_) => (s, "")
		}
		digits = |p| p.to_utf8().all(Bytes.is_digit)
		if whole == "" or !digits(whole) or !digits(frac) or frac.count_utf8_bytes() > 2 or whole.count_utf8_bytes() > 6 return Err(NotANumber)
		w = U64.from_str(whole) ?? 0
		f = U64.from_str(Str.concat(frac, Str.repeat("0", 2 - frac.count_utf8_bytes()))) ?? 0
		Ok(w * 100 + f)
	}

	## A tempo in hundredths as text: "128", "127.5".
	tempo_text : U64 -> Str
	tempo_text = |n| {
		whole = (n // 100).to_str()
		frac = n % 100
		match frac {
			0 => whole
			_ if frac % 10 == 0 => "${whole}.${(frac // 10).to_str()}"
			_ => "${whole}.${if (frac < 10) "0" else ""}${frac.to_str()}"
		}
	}

	## An energy level, 1 to 10, as Mixed In Key writes it.
	energy_from : Source -> Field(U8)
	energy_from = |raw| match raw {
		Missing => Missing
		TooBig(size) => TooBig(size)
		Known(t) if t.trim() == "" => Missing
		Known(t) => match U64.from_str(t.trim()) {
			Ok(n) if n >= 1 and n <= 10 => Known(n.to_u8_wrap())
			_ => Invalid(t.trim())
		}
	}

	## Stars from a rating on any scale; a percentage rounds to the nearest fifth.
	stars : Rating -> U8
	stars = |r| match r {
		Popm(p) => Model.popm_stars(p)
		Stars(s) => s.count()
		Percent(p) => (p.value() + 10) // 20
	}

	## The rating's number on its own scale.
	rating_value : Rating -> U8
	rating_value = |r| match r {
		Popm(p) => p
		Stars(s) => s.count()
		Percent(p) => p.value()
	}

	## Stars from a POPM rating, on the scale Windows Media Player writes:
	## 1, 64, 128, 196 and 255 for one to five stars.
	popm_stars : U8 -> U8
	popm_stars = |r| match r {
		0 => 0
		_ if r < 64 => 1
		_ if r < 128 => 2
		_ if r < 196 => 3
		_ if r < 255 => 4
		_ => 5
	}

	# Lists of text.

	## Values trimmed, empty ones dropped, the rest joined with "; ".
	joined : List(Str) -> Str
	joined = |values| Str.join_with(values.map(Str.trim).keep_if(|v| v != ""), "; ")

	## The distinct values, in order, at most max_values of them, so checking
	## for repeats stays cheap.
	distinct : List(Str) -> List(Str)
	distinct = |values| values.fold([], |seen, v| if (seen.len() >= Model.max_values or seen.contains(v)) seen else seen.append(v))

	## A warning for each name that appears more than once, such as
	## "key COMMENT appears 2 times". `noun` names what the names are.
	repeats : List(Str), Str -> List(Str)
	repeats = |names, noun| {
		# A name joins `order` on its second appearance, so the warnings follow
		# the order in which repeats show up.
		tally = names.fold(
			{ counts: Dict.empty(), order: [] },
			|acc, name| {
				seen = acc.counts.get(name) ?? 0.U64
				{ counts: acc.counts.insert(name, seen + 1), order: if (seen == 1) acc.order.append(name) else acc.order }
			},
		)
		tally.order.map(|k| "${noun} ${k} appears ${(tally.counts.get(k) ?? 0).to_str()} times")
	}

	## The texts whose condition holds, in order: the flags or warnings that apply.
	texts_if : List((Bool, Str)) -> List(Str)
	texts_if = |pairs| pairs.keep_if(|(on, _)| on).map(|(_, t)| t)

	## The most distinct values kept for one field, such as genres.
	max_values : U64
	max_values = 64

	# Frames.

	## A picture, and what its frame holds past the image's own end, when
	## anything: the byte count and the frames found there, which an earlier
	## tag left behind when a tagger gave the picture too big a size.
	Picture : { mime : Str, kind : U32, desc : Str, size : U64, data : List(U8), after : Opt({ size : U64, frames : List(Str) }) }

	## A frame's picture, when it holds one.
	picture_of : Frame -> Try(Picture, [NotPicture])
	picture_of = |f| match f.body {
		Picture(p) => Ok(p)
		_ => Err(NotPicture)
	}

	## A tag of no known kind, holding the region's size and why.
	unknown : List(U8), Str -> Tag
	unknown = |bytes, why| { kind: Unknown, size: bytes.len(), flags: [], warnings: [why], frames: [], clean: Model.empty_clean }

	# Audio: what a file's sound is, beside its tags.

	## A file's audio, by where its numbers come from: an MPEG stream's
	## frames, MPEG streams laid end to end with tags between them (two or
	## more, in order), the sound track of an MP4 file, or a FLAC stream.
	Audio : [
		Mpeg(MpegStream),
		Joined({ first : MpegStream, second : MpegStream, rest : List(MpegStream) }),
		Mp4Track(Mp4Track),
		FlacStream(FlacStream),
	]

	## The MPEG audio versions: MPEG-1 (ISO 11172-3), MPEG-2 (ISO 13818-3)
	## and MPEG-2.5, an unofficial extension to lower sample rates.
	MpegVersion : [Mpeg1, Mpeg2, Mpeg25]

	MpegLayer : [Layer1, Layer2, Layer3]

	ChannelMode : [Stereo, JointStereo, DualChannel, Mono]

	## An MPEG audio frame header whose every field holds an allowed value.
	## The bit rate is in kbps.
	MpegHeader : { version : MpegVersion, layer : MpegLayer, kbps : U64, sample_rate : U64, padded : Bool, mode : ChannelMode }

	## One MPEG stream: its first audio frame's header, the encoder its info
	## frame names, and how long it is.
	MpegStream : { header : MpegHeader, encoder : Opt(Str), length : MpegLength }

	## How an MPEG stream's length is known. `Counted` takes what its info
	## frame counts. `Sized` has no info frame: the audio's bytes from the
	## first frame, and whether the first frames' bit rates differ. `Walked`
	## has no info frame either, but every frame header was read, as --deep
	## does. `Miscounted` has an info frame that counts clearly fewer bytes
	## than the audio holds, as when two files are joined, or clearly more,
	## as when a download was cut: the audio's bytes, and what the info frame
	## counts. `WalkedMiscounted` is such a stream with every frame header
	## past the info frame read: the audio's bytes, the walk, and what the
	## info frame counts.
	MpegLength : [
		Counted(InfoCount),
		Sized({ bytes : U64, vbr : Bool }),
		Walked(MpegWalk),
		Miscounted({ bytes : U64, claim : InfoCount }),
		WalkedMiscounted({ bytes : U64, walk : MpegWalk, claim : InfoCount }),
	]

	## What an info frame counts: its kind, the frames after it, the bytes
	## of the stream (the info frame included), taken from the audio's size
	## when it leaves them out, and the encoder delay and padding when a
	## LAME tag gives them.
	InfoCount : { info : InfoFrame, frames : U64, bytes : U64, gap : Opt(Gap) }

	## A stream read frame header by frame header: its frames and the bytes
	## they take, whether their bit rates differ, the bytes skipped between
	## broken frames, and how the stream ends.
	MpegWalk : { frames : U64, bytes : U64, vbr : Bool, skipped : U64, tail : MpegTail }

	## What follows a stream's last whole frame: nothing, bytes that hold
	## no frame, or a frame cut short by the end of the audio, and how many
	## bytes either takes.
	MpegTail : [Clean, Junk(U64), Cut(U64)]

	## How much of a stretch of audio the host sends: its first bytes, or,
	## with --deep, all of it.
	Reach : [Start, Whole]

	## The kinds of info frame: Xing (variable bit rate), Info (LAME's name
	## for it in a constant bit rate stream), and Fraunhofer's VBRI.
	InfoFrame : [Xing, Info, Vbri]

	## The samples an encoder added before and after the audio, which a
	## gapless player skips.
	Gap : { delay : U64, padding : U64 }

	## The sound track of an MP4 file: its codec, from the sample entry;
	## sample rate, channels and, for ALAC, bits per sample; the bytes of its
	## samples, when its sample size table gives them; its length in the
	## track's time units; and the encoding tool the tags name.
	Mp4Track : { codec : Mp4Codec, sample_rate : U64, channels : U64, bits : Opt(U64), bytes : Opt(U64), duration : Duration, encoder : Opt(Str) }

	## A codec named by its sample entry, or the entry's four characters.
	Mp4Codec : [Aac, Alac, Mp3, OtherCodec(Str)]

	## A length in units of 1 / `scale` seconds, `scale` never 0.
	Duration :: { units : U64, scale : U64 }.{
		from : U64, U64 -> Try(Duration, [NoScale])
		from = |units, scale| if (scale == 0) Err(NoScale) else Ok(Duration.{ units, scale })

		## The length in milliseconds, to the nearest.
		millis : Duration -> U64
		millis = |Duration.{ units, scale }| ((units.to_u128() * 1000 + scale.to_u128() // 2) // scale.to_u128()).to_u64_wrap()

		## The average bit rate of `bytes` over the length, in kbps to the
		## nearest; Missing for a length of 0.
		kbps : Duration, U64 -> Opt(U64)
		kbps = |Duration.{ units, scale }, bytes| {
			if units == 0 return Missing
			bits = bytes.to_u128() * 8 * scale.to_u128()
			per_second = units.to_u128() * 1000
			Known(((bits + per_second // 2) // per_second).to_u64_wrap())
		}

		is_eq : Duration, Duration -> Bool
		is_eq = |Duration.{ units: a, scale: x }, Duration.{ units: b, scale: y }| a == b and x == y
	}

	## A FLAC stream, from STREAMINFO: sample rate, channels, bits per
	## sample and samples per channel when it gives them; the bytes of its
	## audio frames; and the vendor string, which names the encoder.
	FlacStream : { sample_rate : U64, channels : U64, bits : U64, samples : Opt(U64), bytes : U64, encoder : Opt(Str) }

}

expect Model.position(Known("3/12")) == Known({ number: Known(3), total: Known(12) })
expect Model.position(Known("/12")) == Known({ number: Missing, total: Known(12) })
expect Model.position(Known("0/0")) == Missing
expect Model.position(Known("A1")) == Invalid("A1")
expect Model.position(Known("3/x")) == Invalid("3/x")
expect Model.Date.parse("2004").map_ok(Model.Date.year) == Ok(2004)
expect Model.Date.parse("20041").is_err()
expect Model.Date.parse("2004-02-30").is_err()
expect Model.Date.parse("2004-02-29").map_ok(Model.Date.to_str) == Ok("2004-02-29")
expect Model.Date.parse("2009-03-30T07:00:00Z").map_ok(Model.Date.to_str) == Ok("2009-03-30T07:00:00")
expect Model.Date.parse("80s").is_err()
expect Model.Date.parse("1021").is_err()
expect Model.date_from(Known("2006 / 2016")) == Invalid("2006 / 2016")
expect Model.stars(Popm(196)) == 4
expect Model.StarCount.from(9) == Err(OutOfRange)
expect Model.Percentage.from(101) == Err(OutOfRange)
expect match Model.Percentage.from(80) {
	Ok(p) => Model.stars(Percent(p)) == 4
	Err(_) => False
}
expect Model.repeats(["a", "b", "b", "a", "b"], "key") == ["key b appears 3 times", "key a appears 2 times"]
expect Model.texts_if([(True, "x"), (False, "y"), (True, "z")]) == ["x", "z"]
expect Model.joined([" a ", "", "b"]) == "a; b"
expect Model.distinct(["a", "b", "a"]) == ["a", "b"]

expect Model.key_from(Known("1m")) == Model.key_from(Known("Am")) and Model.key_from(Known("8A")) == Model.key_from(Known("Am"))
expect match Model.key_from(Known("F#m")) {
	Known(k) => Model.MusicalKey.camelot(k) == "11A" and Model.MusicalKey.name(k) == "F#m"
	_ => False
}
expect match Model.key_from(Known("10d")) {
	Known(k) => Model.MusicalKey.name(k) == "Eb" and Model.MusicalKey.camelot(k) == "5B"
	_ => False
}
expect Model.key_from(Known("H minor")) == Invalid("H minor")
expect Model.tempo_from(Known("127.5")) == Known(12750)
expect Model.tempo_from(Known("128 BPM")) == Fixed({ value: 12800, raw: "128 BPM", how: UnitRemoved })
expect Model.tempo_from(Known("2")) == Invalid("2")
expect Model.tempo_text(12750) == "127.5" and Model.tempo_text(12805) == "128.05"
expect Model.energy_from(Known("6")) == Known(6) and Model.energy_from(Known("11")) == Invalid("11")

# A run of digits too large for a U64 is no number, and a key of them is
# invalid rather than a crash.
expect Model.decimal("0042".to_utf8()) == Ok(42) and Model.decimal("18446744073709551615".to_utf8()) == Ok(U64.highest)
expect Model.decimal("18446744073709551616".to_utf8()) == Err(NotDecimal) and Model.decimal([]) == Err(NotDecimal) and Model.decimal("+1".to_utf8()) == Err(NotDecimal)
expect Model.key_from(Known("9999999999999999999999999m")) == Invalid("9999999999999999999999999m")

# A date part too long to be one is invalid, not a crash on the digits.
expect Model.date_from(Known("2004-9999999999999999999999999")) == Invalid("2004-9999999999999999999999999")
expect Model.date_from(Known("9999999999999999999999999")) == Invalid("9999999999999999999999999")
