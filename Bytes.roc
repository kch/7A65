## Reading numbers and text out of tag bytes. Every read is bounds-checked:
## a byte past the end reads as 0.
Bytes :: [].{

	## The byte at `i`, or 0 past the end.
	byte : List(U8), U64 -> U8
	byte = |b, i| b.get(i) ?? 0

	# Byte classes

	## An ASCII digit.
	is_digit : U8 -> Bool
	is_digit = |x| x >= '0' and x <= '9'

	## An ASCII capital letter.
	is_upper : U8 -> Bool
	is_upper = |x| x >= 'A' and x <= 'Z'

	## The ASCII delete character, the one control code above the printable ones.
	delete : U8
	delete = 0x7F

	## Printable ASCII, space included.
	is_printable : U8 -> Bool
	is_printable = |x| x >= ' ' and x < Bytes.delete

	## An ASCII control code.
	is_control : U8 -> Bool
	is_control = |x| x < ' ' or x == Bytes.delete

	## A byte's top bit, set on every byte that isn't ASCII.
	high_bit : U8
	high_bit = 0x80

	is_ascii : U8 -> Bool
	is_ascii = |x| x < Bytes.high_bit

	## The fixed top bits of each kind of UTF-8 byte (RFC 3629 section 3): a
	## continuation byte, and the lead byte of a 2, 3 or 4 byte character.
	continuation_mark : U8
	continuation_mark = 0x80

	lead2_mark : U8
	lead2_mark = 0xC0

	lead3_mark : U8
	lead3_mark = 0xE0

	lead4_mark : U8
	lead4_mark = 0xF0

	## A UTF-8 continuation byte.
	is_continuation : U8 -> Bool
	is_continuation = |x| x >= Bytes.continuation_mark and x < Bytes.lead2_mark

	## How many bytes the character led by `x` takes, or 0 when `x` leads none
	## of more than one byte. 0xF8 and up count as leading three.
	utf8_len : U8 -> U64
	utf8_len = |x| match x {
		_ if x >= Bytes.lead4_mark and x < 0xF8 => 4
		_ if x >= Bytes.lead3_mark => 3
		_ if x >= Bytes.lead2_mark => 2
		_ => 0
	}

	## The C1 range, 0x80 to 0x9F: control codes in Latin-1, printable
	## characters in Windows-1252.
	c1_first : U8
	c1_first = 0x80

	is_c1 : U8 -> Bool
	is_c1 = |x| x >= Bytes.c1_first and x <= 0x9F

	## The first byte of an MPEG audio frame's sync word.
	sync_byte : U8
	sync_byte = 0xFF

	## An MPEG frame sync (ISO 11172-3): 11 set bits, so 0xFF and then a byte
	## with its top three set.
	is_frame_sync : U8, U8 -> Bool
	is_frame_sync = |first, second| first == Bytes.sync_byte and second >= 0xE0

	# Signatures

	## UTF-16 byte order marks, little and big endian.
	bom_le : List(U8)
	bom_le = [0xFF, 0xFE]

	bom_be : List(U8)
	bom_be = [0xFE, 0xFF]

	## The byte that starts every JPEG marker (ITU T.81 section B.1.1).
	jpeg_marker : U8
	jpeg_marker = 0xFF

	## JPEG marker codes: TEM, start and end of image, start of scan, and the
	## first and last restart.
	jpeg_tem : U8
	jpeg_tem = 0x01

	jpeg_soi : U8
	jpeg_soi = 0xD8

	jpeg_eoi : U8
	jpeg_eoi = 0xD9

	jpeg_sos : U8
	jpeg_sos = 0xDA

	jpeg_first_restart : U8
	jpeg_first_restart = 0xD0

	jpeg_last_restart : U8
	jpeg_last_restart = 0xD7

	is_restart : U8 -> Bool
	is_restart = |marker| marker >= Bytes.jpeg_first_restart and marker <= Bytes.jpeg_last_restart

	## The bytes a JPEG image starts and ends with.
	jpeg_start : List(U8)
	jpeg_start = [Bytes.jpeg_marker, Bytes.jpeg_soi]

	jpeg_end_bytes : List(U8)
	jpeg_end_bytes = [Bytes.jpeg_marker, Bytes.jpeg_eoi]

	## The start of a PNG's signature, and the whole of it (RFC 2083 section 3.1).
	png_start : List(U8)
	png_start = [0x89, 'P', 'N', 'G']

	png_signature : List(U8)
	png_signature = Bytes.png_start.concat([0x0D, 0x0A, 0x1A, 0x0A])

	## The type of a PNG's last chunk.
	png_last : List(U8)
	png_last = "IEND".to_utf8()

	gif_start : List(U8)
	gif_start = "GIF".to_utf8()

	## The last byte of a GIF.
	gif_trailer : U8
	gif_trailer = ';'

	bmp_start : List(U8)
	bmp_start = "BM".to_utf8()

	# Numbers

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

	## A 16-bit little-endian number at `i`.
	le16 : List(U8), U64 -> U64
	le16 = |b, i| Bytes.byte(b, i + 1).to_u64() * 256 + Bytes.byte(b, i).to_u64()

	## A 32-bit little-endian number at `i`.
	le32 : List(U8), U64 -> U64
	le32 = |b, i| [3, 2, 1, 0].fold(0, |acc, k| acc * 256 + Bytes.byte(b, i + k).to_u64())

	## A 64-bit little-endian number at `i`.
	le64 : List(U8), U64 -> U64
	le64 = |b, i| [7, 6, 5, 4, 3, 2, 1, 0].fold(0, |acc, k| U64.shl_wrap(acc, 8) + Bytes.byte(b, i + k).to_u64())

	## `a - b`, or 0 when `b` is larger.
	sat_sub : U64, U64 -> U64
	sat_sub = |a, b| if (a > b) a - b else 0

	## Latin-1 bytes as text: each byte is the code point of the same number.
	latin1 : List(U8) -> Str
	latin1 = |b| Str.from_utf8_lossy(b.fold(List.with_capacity(b.len()), Bytes.append_latin1))

	## `out` with one Latin-1 byte appended as UTF-8: one byte below 0x80, two above.
	append_latin1 : List(U8), U8 -> List(U8)
	append_latin1 = |out, x|
		if (Bytes.is_ascii(x))
			out.append(x)
		else
			out.append(U8.bitwise_or(Bytes.lead2_mark, U8.shr_zf_wrap(x, 6))).append(U8.bitwise_or(Bytes.continuation_mark, U8.bitwise_and(x, 0x3F)))

	## Windows-1252 bytes as text: Latin-1, except 0x80 to 0x9F, which hold
	## curly quotes, dashes, the euro sign and so on. The five codes the table
	## leaves unassigned read as Latin-1.
	windows1252 : List(U8) -> Str
	windows1252 = |b| {
		table = [0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178]
		Str.from_utf8_lossy(b.join_map(|x| Bytes.utf8_of(if (Bytes.is_c1(x)) table.get((x - Bytes.c1_first).to_u64()) ?? x.to_u32() else x.to_u32())))
	}

	## The UTF-8 bytes of one code point below 0x10000.
	utf8_of : U32 -> List(U8)
	utf8_of = |cp| {
		if cp < 0x80 return [cp.to_u8_wrap()]
		lead2 = Bytes.lead2_mark.to_u32()
		lead3 = Bytes.lead3_mark.to_u32()
		more = Bytes.continuation_mark.to_u32()
		if cp < 0x800 return [(lead2 + cp // 64).to_u8_wrap(), (more + cp % 64).to_u8_wrap()]
		[(lead3 + cp // 4096).to_u8_wrap(), (more + (cp // 64) % 64).to_u8_wrap(), (more + cp % 64).to_u8_wrap()]
	}

	## The Latin-1 bytes of a text whose every character is below 0x100,
	## undoing a Latin-1 reading; Err when a character is above that.
	latin1_bytes : Str -> Try(List(U8), [NotLatin1])
	latin1_bytes = |s|
		s.to_utf8()
			.fold_try(
				{ out: [], lead: Missing },
				|state, x| match (state.lead, x) {
					(Missing, _) if Bytes.is_ascii(x) => Ok({ ..state, out: state.out.append(x) })
					(Missing, 0xC2) | (Missing, 0xC3) => Ok({ ..state, lead: Known(x) })
					(Known(lead), _) if Bytes.is_continuation(x) => Ok({ out: state.out.append((lead - Bytes.lead2_mark) * 64 + (x - Bytes.continuation_mark)), lead: Missing })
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
		if b.all(Bytes.is_ascii) return Err(NotDouble)
		bytes = Bytes.latin1_bytes(s) ? |_| NotDouble
		if bytes.all(Bytes.is_ascii) return Err(NotDouble)
		Str.from_utf8(bytes).map_err(|_| NotDouble)
	}

	## Whether bytes end the way an image does: JPEG's end-of-image marker,
	## PNG's IEND chunk with its checksum, or GIF's trailer. The host reads a
	## picture frame whole only when they don't, so only then is the middle
	## real.
	ends_like_image : List(U8) -> Bool
	ends_like_image = |b| {
		n = b.len()
		# The 8 bytes a PNG ends with are IEND's type and checksum.
		b.ends_with(Bytes.jpeg_end_bytes) or (n >= 8 and b.sublist({ start: n - 8, len: 4 }) == Bytes.png_last) or b.ends_with([Bytes.gif_trailer])
	}

	## Where an image's own bytes end, by its format's structure: past PNG's
	## IEND chunk, or past JPEG's end-of-image marker. Missing for other
	## formats, or when the structure breaks first.
	image_end : List(U8) -> [Missing, Known(U64)]
	image_end = |b| match b {
		_ if b.starts_with(Bytes.png_signature) => Bytes.png_end(b)
		_ if b.starts_with(Bytes.jpeg_start) => Bytes.jpeg_end(b)
		_ => Missing
	}

	## The bytes a PNG chunk takes besides its data.
	png_chunk : U64
	png_chunk = 12

	## PNG: chunks of a 4-byte length, a 4-byte type, the data and a 4-byte
	## checksum, the last one IEND.
	png_end : List(U8) -> [Missing, Known(U64)]
	png_end = |b| {
		var $pos = Bytes.png_signature.len()
		while $pos + Bytes.png_chunk <= b.len() {
			next = $pos + Bytes.png_chunk + Bytes.be32(b, $pos)
			if b.sublist({ start: $pos + 4, len: 4 }) == Bytes.png_last return Known(next)
			if next > b.len() return Missing
			$pos = next
		}
		Missing
	}

	## JPEG: markers FF xx, most followed by a 2-byte length; after a start of
	## scan the entropy-coded data runs to the next marker that isn't a
	## stuffed FF 00 or a restart FF D0 to FF D7; FF D9 ends the image.
	jpeg_end : List(U8) -> [Missing, Known(U64)]
	jpeg_end = |b| {
		var $pos = 2
		while $pos + 2 <= b.len() {
			if Bytes.byte(b, $pos) != Bytes.jpeg_marker return Missing
			marker = Bytes.byte(b, $pos + 1)
			$pos = match marker {
				m if m == Bytes.jpeg_eoi => return Known($pos + 2)
				# A fill byte before the marker's code.
				m if m == Bytes.jpeg_marker => $pos + 1
				m if m == Bytes.jpeg_tem or Bytes.is_restart(m) => $pos + 2
				m if m == Bytes.jpeg_sos => Bytes.scan_end(b, $pos + 2 + Bytes.be16(b, $pos + 2))
				_ => $pos + 2 + Bytes.be16(b, $pos + 2)
			}
		}
		Missing
	}

	## The first marker at or after `from` that ends entropy-coded data.
	scan_end : List(U8), U64 -> U64
	scan_end = |b, from| {
		var $pos = from
		while $pos + 1 < b.len() {
			next = Bytes.byte(b, $pos + 1)
			if Bytes.byte(b, $pos) == Bytes.jpeg_marker and next != 0 and !Bytes.is_restart(next) return $pos
			$pos = $pos + 1
		}
		b.len()
	}

	## Standard base64 (RFC 4648), padded.
	base64 : List(U8) -> Str
	base64 = |b| {
		alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".to_utf8()
		# Three bytes make four digits; a short last group keeps one digit more
		# than its bytes and pads the rest with "=".
		group : U8, U8, U8, U64 -> List(U8)
		group = |x, y, z, keep| {
			n = x.to_u64() * 65536 + y.to_u64() * 256 + z.to_u64()
			[n // 262144, (n // 4096) % 64, (n // 64) % 64, n % 64]
				.take_first(keep)
				.map(|d| alphabet.get(d) ?? '=')
				.concat(List.repeat('=', 4 - keep))
		}
		digits = b.chunks_of(3).join_map(|c| match c {
			[x, y, z] => group(x, y, z, 4)
			[x, y] => group(x, y, 0, 3)
			[x] => group(x, 0, 0, 2)
			_ => []
		})
		Str.from_utf8_lossy(digits)
	}

	## UTF-8 bytes as text, with whether they were valid; invalid bytes read
	## as replacement characters.
	utf8 : List(U8) -> { text : Str, ok : Bool }
	utf8 = |b| match Str.from_utf8(b) {
		Ok(text) => { text, ok: True }
		Err(_) => { text: Str.from_utf8_lossy(b), ok: False }
	}

	## The most bytes `hex` shows.
	hex_shown : U64
	hex_shown = 16

	## The first `hex_shown` bytes in hex, with "..." when there are more.
	hex : List(U8) -> Str
	hex = |d| {
		out = Str.join_with(d.take_first(Bytes.hex_shown).map(Bytes.hex_byte), " ")
		if (d.len() > Bytes.hex_shown) "${out} ..." else out
	}

	## Every byte as two lowercase hex digits, with nothing between them.
	hex_all : List(U8) -> Str
	hex_all = |d| Str.join_with(d.map(Bytes.hex_byte), "")

	## One byte as two lowercase hex digits.
	hex_byte : U8 -> Str
	hex_byte = |x| {
		digits = "0123456789abcdef".to_utf8()
		Str.from_utf8_lossy([digits.get((x // 16).to_u64()) ?? '0', digits.get((x % 16).to_u64()) ?? '0'])
	}
}

expect Bytes.be32([0, 0, 1, 2], 0) == 258
expect Bytes.le32([2, 1, 0, 0], 0) == 258
expect Bytes.le16([2, 1], 0) == 258 and Bytes.le16([2], 0) == 2
expect Bytes.le64([1, 0, 0, 0, 0, 0, 0, 0x80], 0) == 0x8000000000000001
expect Bytes.be24([1, 0, 0], 0) == 65536
expect Bytes.byte([1], 5) == 0
expect Bytes.sat_sub(2, 5) == 0
expect Bytes.latin1([0x63, 0x61, 0x66, 0xE9]) == "caf\u(e9)"
expect Bytes.hex([0, 255, 16]) == "00 ff 10"
expect Bytes.hex_all([0x52, 0xC3, 0xB8, 0x0A]) == "52c3b80a" and Bytes.hex_all([]) == ""
expect Bytes.windows1252([0x93, 0x41, 0x94, 0x80]) == "\u(201C)A\u(201D)\u(20AC)"
expect Bytes.latin1_bytes("caf\u(e9)") == Ok([0x63, 0x61, 0x66, 0xE9])
expect Bytes.latin1_bytes("\u(201C)").is_err()

expect Bytes.base64("Man".to_utf8()) == "TWFu" and Bytes.base64("Ma".to_utf8()) == "TWE=" and Bytes.base64("M".to_utf8()) == "TQ==" and Bytes.base64([]) == ""

# An image's own end: past PNG's IEND chunk, past JPEG's end-of-image marker
# (a stuffed FF 00 in the scan data doesn't end it).
expect {
	png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 1].concat("IHDR".to_utf8()).concat([7, 1, 2, 3, 4]).concat([0, 0, 0, 0]).concat("IEND".to_utf8()).concat([9, 9, 9, 9])
	jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 1, 2, 0xFF, 0xDA, 0, 2, 5, 0xFF, 0, 6, 0xFF, 0xD9]
	Bytes.image_end(png.concat([1, 2, 3])) == Known(png.len())
		and Bytes.image_end(jpeg.concat([1, 2])) == Known(jpeg.len())
		and Bytes.image_end([1, 2, 3]) == Missing
		and Bytes.ends_like_image(jpeg) and Bytes.ends_like_image(png) and !Bytes.ends_like_image(png.concat([0]))
}
