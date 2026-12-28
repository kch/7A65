## The tag model every reader shares: what one tag region holds, as raw
## frames and as a clean record. These are plain aliases, so a tag built in
## one module matches by its bare tags in another.
Model :: [].{

	## A value a tag may or may not hold.
	Opt(a) : [Missing, Known(a)]

	## How a clean value was repaired from what the tag held.
	Fix : [
		Windows1252AsLatin1,
		Utf8AsLatin1,
		DoubleEncodedUtf8,
		Utf8InId3v23,
		Utf16WithoutBom,
		Utf16WrongBom,
		Utf16OddLength,
		TrimmedNul,
	]

	## The JSON name of a fix.
	fix_name : Fix -> Str
	fix_name = |fix| match fix {
		Windows1252AsLatin1 => "windows-1252-as-latin1"
		Utf8AsLatin1 => "utf8-as-latin1"
		DoubleEncodedUtf8 => "double-encoded-utf8"
		Utf8InId3v23 => "utf8-in-id3v2.3"
		Utf16WithoutBom => "utf16-without-bom"
		Utf16WrongBom => "utf16-wrong-bom"
		Utf16OddLength => "utf16-odd-length"
		TrimmedNul => "trimmed-nul"
	}

	## A clean field, judged: absent, present and valid, repaired into a valid
	## value from the raw text (saying how), or present but not usable.
	Field(a) : [Missing, Known(a), Fixed({ value : a, raw : Str, how : Fix }), Invalid(Str)]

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

	## One tag region, as read.
	Tag : {
		kind : Kind,
		size : U64,
		flags : List(Str),
		warnings : List(Str),
		frames : List(Frame),
		clean : Clean,
	}

	## One frame of an ID3v2 tag, or one field of a fixed-layout tag. A frame
	## that could not be read keeps its ID and size, with warnings saying why.
	Frame : { id : Str, size : U64, flags : List(Str), warnings : List(Str), body : Body }

	## A comment or lyrics: language, description, text.
	Note : { lang : Str, desc : Str, text : Str }

	## What a frame holds, by what its ID says it is.
	Body : [
		Text(List(Str)),
		UserText({ desc : Str, values : List(Str) }),
		Comment(Note),
		Lyrics(Note),
		Picture({ mime : Str, kind : U32, desc : Str, size : U64, data : List(U8) }),
		Url(Str),
		UserUrl({ desc : Str, url : Str }),
		Popularimeter({ email : Str, rating : U8, count : U64 }),
		Owned({ owner : Str, size : U64, preview : Str }),
		Object({ mime : Str, file : Str, desc : Str, size : U64 }),
		Field(Str),
		Compressed,
		Encrypted,
		Unknown({ preview : Str }),
	]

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
			if parts.any(|p| p.is_empty() or !p.all(Date.is_digit)) return Err(InvalidDate)
			lens = parts.map(List.len)
			v = parts.map(Date.digits_value)
			y = v.get(0) ?? 0
			if lens.get(0) != Ok(4) or y < 1860 or y > 2100 return Err(InvalidDate)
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

		## The date with a time of "HH:MM" or "HH:MM:SS".
		with_time : U64, U64, U64, List(U8) -> Try(Date, [InvalidDate])
		with_time = |y, m, d, t| {
			fields = t.split_on(':')
			if fields.any(|f| f.len() != 2 or !f.all(Date.is_digit)) return Err(InvalidDate)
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

		is_digit : U8 -> Bool
		is_digit = |x| x >= '0' and x <= '9'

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

	## A date field from a tag's text: Known when it parses, Invalid with the
	## text when it doesn't, Missing when there is none.
	date_from : Opt(Str) -> Field(Date)
	date_from = |raw| match raw {
		Missing => Missing
		Known(t) if t.trim() == "" => Missing
		Known(t) => match Date.parse(t) {
			Ok(found) => Known(found)
			Err(_) => Invalid(t.trim())
		}
	}

	## "1" or "0" as yes or no; anything else is not set.
	flag : Opt(Str) -> Opt(Bool)
	flag = |t| match t {
		Known(v) if v.trim() == "1" => Known(True)
		Known(v) if v.trim() == "0" => Known(False)
		_ => Missing
	}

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

	## Known with an Ok's value, Missing for an Err.
	opt : Try(a, e) -> Opt(a)
	opt = |t| match t {
		Ok(v) => Known(v)
		Err(_) => Missing
	}

	## Values trimmed, empty ones dropped, the rest joined with "; ".
	joined : List(Str) -> Str
	joined = |values| Str.join_with(values.map(Str.trim).keep_if(|v| v != ""), "; ")

	## The distinct values, in order, at most max_values of them, so checking
	## for repeats stays cheap.
	distinct : List(Str) -> List(Str)
	distinct = |values| values.fold([], |seen, v| if (seen.len() >= Model.max_values or seen.contains(v)) seen else seen.append(v))

	## A field's usable value: Known, or the value a fix produced.
	usable : Field(a) -> Opt(a)
	usable = |f| match f {
		Known(v) => Known(v)
		Fixed({ value: v, .. }) => Known(v)
		_ => Missing
	}

	## The clean record's date as text, for output.
	date_text : Clean -> Opt(Str)
	date_text = |c| match Model.usable(c.date) {
		Known(found) => Known(Date.to_str(found))
		Missing => Missing
	}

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

	## A track or disc position. Either half can be missing on its own:
	## "3", "3/12" and "/12" all turn up.
	Position : { number : Opt(U64), total : Opt(U64) }

	## The tag's fields in one shape, whatever kind of tag it came from. The
	## year and the star count are derived (from the date and the rating), so
	## they can never disagree with what they come from.
	Clean : {
		title : Opt(Str),
		artist : Opt(Str),
		album : Opt(Str),
		album_artist : Opt(Str),
		track : Field(Position),
		disc : Field(Position),
		date : Field(Date),
		genres : List(Str),
		comment : Opt(Str),
		bpm : Opt(Str),
		key : Opt(Str),
		compilation : Opt(Bool),
		rating : Opt(Rating),
		composer : Opt(Str),
		grouping : Opt(Str),
		pictures : U64,
		lyrics : Bool,
	}

	## The most distinct values kept for one field, such as genres.
	max_values : U64
	max_values = 64

	## A number from text, ignoring surrounding spaces.
	number : Str -> Opt(U64)
	number = |s| match U64.from_str(s.trim()) {
		Ok(n) => Known(n)
		Err(_) => Missing
	}

	## Text with surrounding spaces dropped, or Missing when nothing is left.
	text : Str -> Opt(Str)
	text = |s| if (s.trim() == "") Missing else Known(s.trim())

	## A track or disc position from text: "3", "3/12" or "/12". Each half
	## is digits or empty, and 0 counts as unset. Anything else, such as a
	## vinyl side "A1" or "3/x", is Invalid with the text.
	position : Opt(Str) -> Field(Position)
	position = |t| match t {
		Missing => Missing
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
		if !s.to_utf8().all(|x| x >= '0' and x <= '9') return Err(NotDigits)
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

	## The year of a clean record's date.
	clean_year : Clean -> Opt(U64)
	clean_year = |c| match Model.usable(c.date) {
		Known(found) => Known(Date.year(found))
		Missing => Missing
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
	popm_stars = |r| {
		if (r == 0)
			0
		else if (r < 64)
			1
		else if (r < 128)
			2
		else if (r < 196)
			3
		else if (r < 255)
			4
		else
			5
	}

	## A frame's picture, when it holds one.
	picture_of : Frame -> Try({ mime : Str, kind : U32, desc : Str, size : U64, data : List(U8) }, [NotPicture])
	picture_of = |f| match f.body {
		Picture(p) => Ok(p)
		_ => Err(NotPicture)
	}

	## A tag of no known kind, holding the region's size and why.
	unknown : List(U8), Str -> Tag
	unknown = |bytes, why| { kind: Unknown, size: bytes.len(), flags: [], warnings: [why], frames: [], clean: Model.empty_clean }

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
		compilation: Missing,
		rating: Missing,
		composer: Missing,
		grouping: Missing,
		pictures: 0,
		lyrics: False,
	}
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
