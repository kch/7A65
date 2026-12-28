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

	## Windows-1252 bytes as text: Latin-1, except 0x80 to 0x9F, which hold
	## curly quotes, dashes, the euro sign and so on. The five codes the table
	## leaves unassigned read as Latin-1.
	windows1252 : List(U8) -> Str
	windows1252 = |b| {
		table = [0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178]
		Str.from_utf8_lossy(b.join_map(|x| Bytes.utf8_of(if (x >= 0x80 and x <= 0x9F) table.get((x - 0x80).to_u64()) ?? x.to_u32() else x.to_u32())))
	}

	## The UTF-8 bytes of one code point below 0x10000.
	utf8_of : U32 -> List(U8)
	utf8_of = |cp| {
		if cp < 0x80 return [cp.to_u8_wrap()]
		if cp < 0x800 return [(0xC0 + cp // 64).to_u8_wrap(), (0x80 + cp % 64).to_u8_wrap()]
		[(0xE0 + cp // 4096).to_u8_wrap(), (0x80 + (cp // 64) % 64).to_u8_wrap(), (0x80 + cp % 64).to_u8_wrap()]
	}

	## The Latin-1 bytes of a text whose every character is below 0x100,
	## undoing a Latin-1 reading; Err when a character is above that.
	latin1_bytes : Str -> Try(List(U8), [NotLatin1])
	latin1_bytes = |s|
		s.to_utf8()
			.fold_try(
				{ out: [], lead: Missing },
				|state, x| match (state.lead, x) {
					(Missing, _) if x < 0x80 => Ok({ ..state, out: state.out.append(x) })
					(Missing, 0xC2) | (Missing, 0xC3) => Ok({ ..state, lead: Known(x) })
					(Known(lead), _) if x >= 0x80 and x < 0xC0 => Ok({ out: state.out.append((lead - 0xC0) * 64 + (x - 0x80)), lead: Missing })
					_ => Err(NotLatin1)
				},
			)
			.map_ok(|state| state.out)


	## Text that is UTF-8 read as Latin-1 and encoded again ("JosÃ©"), undone:
	## every character is below 0x100, some are above 0x7F, and their bytes
	## make valid UTF-8 with a character above 0x7F.
	undo_double_utf8 : Str -> Try(Str, [NotDouble])
	undo_double_utf8 = |s| {
		b = s.to_utf8()
		if !b.any(|x| x >= 0x80) return Err(NotDouble)
		bytes = Bytes.latin1_bytes(s) ? |_| NotDouble
		if !bytes.any(|x| x >= 0x80) return Err(NotDouble)
		Str.from_utf8(bytes).map_err(|_| NotDouble)
	}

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
expect Bytes.windows1252([0x93, 0x41, 0x94, 0x80]) == "\u(201C)A\u(201D)\u(20AC)"
expect Bytes.latin1_bytes("caf\u(e9)") == Ok([0x63, 0x61, 0x66, 0xE9])
expect Bytes.latin1_bytes("\u(201C)").is_err()
