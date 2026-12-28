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
	## stars (0-5), or a percentage. Stars derive from any of them.
	Rating : [Popm(U8), Stars(U8), Percent(U8)]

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
}
