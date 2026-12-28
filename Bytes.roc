## Reading numbers and text out of tag bytes. Every read is bounds-checked:
## a byte past the end reads as 0.
Bytes :: [].{

	## The byte at `i`, or 0 past the end.
	byte : List(U8), U64 -> U8
	byte = |b, i| b.get(i) ?? 0

	## A 16-bit big-endian number at `i`.
	be16 : List(U8), U64 -> U64
	be16 = |b, i| Bytes.byte(b, i).to_u64() * 256 + Bytes.byte(b, i + 1).to_u64()

	## A 24-bit big-endian number at `i`.
	be24 : List(U8), U64 -> U64
	be24 = |b, i| [0, 1, 2].fold(0, |acc, k| acc * 256 + Bytes.byte(b, i + k).to_u64())

	## A 32-bit big-endian number at `i`.
	be32 : List(U8), U64 -> U64
	be32 = |b, i| [0, 1, 2, 3].fold(0, |acc, k| acc * 256 + Bytes.byte(b, i + k).to_u64())

	## A 64-bit big-endian number at `i`.
	be64 : List(U8), U64 -> U64
	be64 = |b, i| [0, 1, 2, 3, 4, 5, 6, 7].fold(0, |acc, k| U64.shl_wrap(acc, 8) + Bytes.byte(b, i + k).to_u64())

	## A 32-bit little-endian number at `i`.
	le32 : List(U8), U64 -> U64
	le32 = |b, i| [3, 2, 1, 0].fold(0, |acc, k| acc * 256 + Bytes.byte(b, i + k).to_u64())

	## `a - b`, or 0 when `b` is larger.
	sat_sub : U64, U64 -> U64
	sat_sub = |a, b| if (a > b) a - b else 0

	## Latin-1 bytes as text: each byte is the code point of the same number.
	latin1 : List(U8) -> Str
	latin1 = |b| Str.from_utf8_lossy(b.fold(List.with_capacity(b.len()), Bytes.append_latin1))

	## `out` with one Latin-1 byte appended as UTF-8: one byte below 0x80, two above.
	append_latin1 : List(U8), U8 -> List(U8)
	append_latin1 = |out, x|
		if (x < 0x80)
			out.append(x)
		else
			out.append(U8.bitwise_or(0xC0, U8.shr_zf_wrap(x, 6))).append(U8.bitwise_or(0x80, U8.bitwise_and(x, 0x3F)))

	## UTF-8 bytes as text, with whether they were valid; invalid bytes read
	## as replacement characters.
	utf8 : List(U8) -> { text : Str, ok : Bool }
	utf8 = |b| match Str.from_utf8(b) {
		Ok(text) => { text, ok: True }
		Err(_) => { text: Str.from_utf8_lossy(b), ok: False }
	}

	## The first 16 bytes in hex, with "..." when there are more.
	hex : List(U8) -> Str
	hex = |d| {
		out = Str.join_with(d.take_first(16).map(Bytes.hex_byte), " ")
		if (d.len() > 16) "${out} ..." else out
	}

	## One byte as two lowercase hex digits.
	hex_byte : U8 -> Str
	hex_byte = |x| {
		digits = "0123456789abcdef".to_utf8()
		Str.from_utf8_lossy([digits.get((x // 16).to_u64()) ?? 0x30, digits.get((x % 16).to_u64()) ?? 0x30])
	}
}

expect Bytes.be32([0, 0, 1, 2], 0) == 258
expect Bytes.le32([2, 1, 0, 0], 0) == 258
expect Bytes.be24([1, 0, 0], 0) == 65536
expect Bytes.byte([1], 5) == 0
expect Bytes.sat_sub(2, 5) == 0
expect Bytes.latin1([0x63, 0x61, 0x66, 0xE9]) == "caf\u(e9)"
expect Bytes.hex([0, 255, 16]) == "00 ff 10"
