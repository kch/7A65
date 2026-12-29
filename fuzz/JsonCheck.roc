## Whether a string is one well-formed JSON value (RFC 8259), so a fuzz
## target can check that what the parsers write is JSON the host can decode.
## Strings are taken as valid UTF-8, which a Roc `Str` always is.

JsonCheck :: [].{

	## Whether `s` is one JSON value with only whitespace around it.
	valid : Str -> Bool
	valid = |s| {
		b = s.to_utf8()
		match JsonCheck.value(b, JsonCheck.space(b, 0), 0) {
			Ok(end) => JsonCheck.space(b, end) == b.len()
			Err(_) => False
		}
	}

	## How deep objects and arrays may nest, far past what the parsers
	## write, so a checker that recurses stays shallow.
	max_depth : U64
	max_depth = 64

	## Where the whitespace from `i` ends.
	space : List(U8), U64 -> U64
	space = |b, i| {
		var $i = i
		while $i < b.len() and [' ', '\t', '\n', '\r'].contains(JsonCheck.at(b, $i)) {
			$i = $i + 1
		}
		$i
	}

	## The byte at `i`, or 0 past the end, which starts no JSON token.
	at : List(U8), U64 -> U8
	at = |b, i| b.get(i) ?? 0

	is_digit : U8 -> Bool
	is_digit = |c| c >= '0' and c <= '9'

	is_hex : U8 -> Bool
	is_hex = |c| JsonCheck.is_digit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F')

	## Where the value starting at `i`, `depth` levels down, ends.
	value : List(U8), U64, U64 -> Try(U64, [Bad])
	value = |b, i, depth| {
		if depth > JsonCheck.max_depth return Err(Bad)
		match JsonCheck.at(b, i) {
			'{' => JsonCheck.members(b, JsonCheck.space(b, i + 1), depth + 1, Object)
			'[' => JsonCheck.members(b, JsonCheck.space(b, i + 1), depth + 1, Array)
			'"' => JsonCheck.string(b, i + 1)
			't' => JsonCheck.word(b, i, "true")
			'f' => JsonCheck.word(b, i, "false")
			'n' => JsonCheck.word(b, i, "null")
			c if c == '-' or JsonCheck.is_digit(c) => JsonCheck.number(b, i)
			_ => Err(Bad)
		}
	}

	## Where an object's or array's members from `i`, the first past its
	## opening and its whitespace, end with its closing.
	members : List(U8), U64, U64, [Object, Array] -> Try(U64, [Bad])
	members = |b, i, depth, kind| {
		close = if (kind == Object) '}' else ']'
		if JsonCheck.at(b, i) == close return Ok(i + 1)
		var $i = i
		while $i < b.len() {
			start = match kind {
				Object => {
					if JsonCheck.at(b, $i) != '"' return Err(Bad)
					colon = JsonCheck.space(b, JsonCheck.string(b, $i + 1)?)
					if JsonCheck.at(b, colon) != ':' return Err(Bad)
					JsonCheck.space(b, colon + 1)
				}
				Array => $i
			}
			next = JsonCheck.space(b, JsonCheck.value(b, start, depth)?)
			match JsonCheck.at(b, next) {
				',' => {
					$i = JsonCheck.space(b, next + 1)
				}
				c if c == close => return Ok(next + 1)
				_ => return Err(Bad)
			}
		}
		Err(Bad)
	}

	## Where the string whose text starts at `i`, past its opening quote,
	## ends with its closing quote. Control characters must be escaped.
	string : List(U8), U64 -> Try(U64, [Bad])
	string = |b, i| {
		var $i = i
		while $i < b.len() {
			match JsonCheck.at(b, $i) {
				'"' => return Ok($i + 1)
				'\\' => {
					$i = JsonCheck.escape(b, $i + 1)?
				}
				c if c < 0x20 => return Err(Bad)
				_ => {
					$i = $i + 1
				}
			}
		}
		Err(Bad)
	}

	## Where the escape whose letter is at `i` ends.
	escape : List(U8), U64 -> Try(U64, [Bad])
	escape = |b, i| match JsonCheck.at(b, i) {
		'u' if b.sublist({ start: i + 1, len: 4 }).len() == 4 and b.sublist({ start: i + 1, len: 4 }).all(JsonCheck.is_hex) => Ok(i + 5)
		c if ['"', '\\', '/', 'b', 'f', 'n', 'r', 't'].contains(c) => Ok(i + 1)
		_ => Err(Bad)
	}

	## Where `w` ends, when it starts at `i`.
	word : List(U8), U64, Str -> Try(U64, [Bad])
	word = |b, i, w| {
		bytes = w.to_utf8()
		if b.sublist({ start: i, len: bytes.len() }) == bytes Ok(i + bytes.len()) else Err(Bad)
	}

	## Where the digits from `i` end.
	digits : List(U8), U64 -> U64
	digits = |b, i| {
		var $i = i
		while $i < b.len() and JsonCheck.is_digit(JsonCheck.at(b, $i)) {
			$i = $i + 1
		}
		$i
	}

	## Where the number at `i` ends: a minus, an integer part without
	## leading zeros, a fraction and an exponent, each but the integer part
	## optional.
	number : List(U8), U64 -> Try(U64, [Bad])
	number = |b, i| {
		start = if (JsonCheck.at(b, i) == '-') i + 1 else i
		whole = match JsonCheck.at(b, start) {
			'0' => start + 1
			c if JsonCheck.is_digit(c) => JsonCheck.digits(b, start)
			_ => return Err(Bad)
		}
		fraction = match JsonCheck.at(b, whole) {
			'.' if JsonCheck.is_digit(JsonCheck.at(b, whole + 1)) => JsonCheck.digits(b, whole + 1)
			'.' => return Err(Bad)
			_ => whole
		}
		match JsonCheck.at(b, fraction) {
			'e' | 'E' => {
				sign = if (['+', '-'].contains(JsonCheck.at(b, fraction + 1))) fraction + 2 else fraction + 1
				if JsonCheck.is_digit(JsonCheck.at(b, sign)) Ok(JsonCheck.digits(b, sign)) else Err(Bad)
			}
			_ => Ok(fraction)
		}
	}
}

expect JsonCheck.valid("{\"a\":[1,-2.5e3,true,null],\"b\":\"x\\u00e9\\n\"}")
expect JsonCheck.valid(" [] ")
expect JsonCheck.valid("{}")
expect !JsonCheck.valid("{\"a\":1,}")
expect !JsonCheck.valid("[1 2]")
expect !JsonCheck.valid("\"tab\there\"")
expect !JsonCheck.valid("\"\\x\"")
expect !JsonCheck.valid("01")
expect !JsonCheck.valid("{\"a\" 1}")
expect !JsonCheck.valid("[1]x")
expect !JsonCheck.valid("")
expect !JsonCheck.valid("\"open")
expect !JsonCheck.valid(Str.join_with(List.repeat("[", 100), ""))
