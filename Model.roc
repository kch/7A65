## The tag model every reader shares: what one tag region holds, as raw
## frames and as a clean record. These are plain aliases, so a tag built in
## one module matches by its bare tags in another.
Model :: [].{

	## A value a tag may or may not hold.
	Opt(a) : [Missing, Known(a)]

	## Which kind of tag a region is, carrying only the facts that kind has.
	## An ID3v1 tag is version 1.1 when its comment's last byte is a track.
	Kind : [
		Id3v2({ major : U8, revision : U8 }),
		Id3v1({ track : Bool }),
		EnhancedTag,
		Ape({ version : U8 }),
		Lyrics3({ version : U8 }),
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
		Picture({ mime : Str, kind : U8, desc : Str, size : U64, data : List(U8) }),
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
		track : Position,
		disc : Position,
		date : Opt(Str),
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

	## "3/12" as number 3 of 12. Either half may be missing.
	position : Opt(Str) -> Position
	position = |t| match t {
		Missing => { number: Missing, total: Missing }
		Known(s) => {
			(a, b) = match s.split_first("/") {
				Ok({ before, after }) => (before, after)
				Err(_) => (s, "")
			}
			{ number: Model.number(a), total: Model.number(b) }
		}
	}

	## The year a date starts with: its first four characters, as a number.
	year_of : Str -> Opt(U64)
	year_of = |date| {
		head = date.to_utf8().take_first(4)
		if (head.len() == 4) Model.number(Str.from_utf8_lossy(head)) else Missing
	}

	## The year a clean record's date starts with.
	year : Clean -> Opt(U64)
	year = |c| match c.date {
		Known(d) => Model.year_of(d)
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

	## A clean record with nothing in it.
	empty_clean : Clean
	empty_clean = {
		title: Missing,
		artist: Missing,
		album: Missing,
		album_artist: Missing,
		track: { number: Missing, total: Missing },
		disc: { number: Missing, total: Missing },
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

expect Model.position(Known("3/12")) == { number: Known(3), total: Known(12) }
expect Model.position(Known("/12")) == { number: Missing, total: Known(12) }
expect Model.year_of("1999-12-24") == Known(1999)
expect Model.stars(Popm(196)) == 4
expect Model.StarCount.from(9) == Err(OutOfRange)
expect Model.Percentage.from(101) == Err(OutOfRange)
expect match Model.Percentage.from(80) {
	Ok(p) => Model.stars(Percent(p)) == 4
	Err(_) => False
}
