## Reads the start of an MPEG audio stream: the first frame's header, and
## what an info frame (Xing, Info or VBRI) and a LAME tag in it say; and,
## given all of a stream that has no info frame, every frame header in it.
##
## The bytes are the first few kilobytes after the tags at the start of a
## file, or with --deep all of a stretch of audio. Junk may come before the
## first frame, so a frame counts only when its header is fully valid and
## the next frame's header follows where it ends. Every read is
## bounds-checked.

import Bytes
import Model

Mpeg :: [].{

	## The length of a frame header (ISO 11172-3 section 2.4.1.3).
	header_len : U64
	header_len = 4

	## Where a header field sits in its byte: how far to shift it down, and
	## the mask that keeps it once shifted. The version and layer are in
	## byte 1, the bit rate index, sample rate index and padding bit in byte
	## 2, the channel mode and emphasis in byte 3.
	Bits : { shift : U8, mask : U8 }

	version_bits : Bits
	version_bits = { shift: 3, mask: 3 }

	layer_bits : Bits
	layer_bits = { shift: 1, mask: 3 }

	bitrate_bits : Bits
	bitrate_bits = { shift: 4, mask: 15 }

	rate_bits : Bits
	rate_bits = { shift: 2, mask: 3 }

	padding_bits : Bits
	padding_bits = { shift: 1, mask: 1 }

	mode_bits : Bits
	mode_bits = { shift: 6, mask: 3 }

	emphasis_bits : Bits
	emphasis_bits = { shift: 0, mask: 3 }

	## The value of a header field in its byte.
	field : U8, Bits -> U8
	field = |x, { shift, mask }| U8.bitwise_and(U8.shr_zf_wrap(x, shift), mask)

	## The reserved values: no bit rate index may be 15 (index 0 is a free
	## format stream, whose frame lengths no header gives, so it isn't read
	## either), no sample rate index 3, no emphasis 2.
	bad_bitrate : U8
	bad_bitrate = 15

	bad_rate : U8
	bad_rate = 3

	bad_emphasis : U8
	bad_emphasis = 2

	## Bit rates in kbps by index 1 to 14: MPEG-1 layers I, II and III
	## (ISO 11172-3 table 3-B.2), then MPEG-2 and 2.5 layer I, and layers II
	## and III (ISO 13818-3 table B.1).
	mpeg1_kbps : List(List(U64))
	mpeg1_kbps = [
		[32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
		[32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
		[32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
	]

	mpeg2_kbps : List(List(U64))
	mpeg2_kbps = [
		[32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
		[8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
		[8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
	]

	## Sample rates by index 0 to 2: MPEG-1's, halved for MPEG-2 and
	## quartered for MPEG-2.5.
	mpeg1_rates : List(U64)
	mpeg1_rates = [44100, 48000, 32000]

	## The frame header at `i`, when every field in it holds an allowed value.
	header : List(U8), U64 -> Try(Model.MpegHeader, [NotHeader])
	header = |b, i| {
		second = Bytes.byte(b, i + 1)
		third = Bytes.byte(b, i + 2)
		fourth = Bytes.byte(b, i + 3)
		if i + Mpeg.header_len > b.len() or !Bytes.is_frame_sync(Bytes.byte(b, i), second) return Err(NotHeader)
		version = match Mpeg.field(second, Mpeg.version_bits) {
			0 => Mpeg25
			2 => Mpeg2
			3 => Mpeg1
			_ => return Err(NotHeader)
		}
		layer = match Mpeg.field(second, Mpeg.layer_bits) {
			1 => Layer3
			2 => Layer2
			3 => Layer1
			_ => return Err(NotHeader)
		}
		index = Mpeg.field(third, Mpeg.bitrate_bits)
		rate_index = Mpeg.field(third, Mpeg.rate_bits)
		if index == 0 or index == Mpeg.bad_bitrate or rate_index == Mpeg.bad_rate or Mpeg.field(fourth, Mpeg.emphasis_bits) == Mpeg.bad_emphasis return Err(NotHeader)
		table = if (version == Mpeg1) Mpeg.mpeg1_kbps else Mpeg.mpeg2_kbps
		layer_row = match layer {
			Layer1 => 0
			Layer2 => 1
			Layer3 => 2
		}
		listed = table.get(layer_row).map_ok(|row| row.get((index - 1).to_u64()) ?? 0) ?? 0
		base_rate = Mpeg.mpeg1_rates.get(rate_index.to_u64()) ?? 0
		sample_rate = match version {
			Mpeg1 => base_rate
			Mpeg2 => base_rate // 2
			Mpeg25 => base_rate // 4
		}
		mode = match Mpeg.field(fourth, Mpeg.mode_bits) {
			0 => Stereo
			1 => JointStereo
			2 => DualChannel
			_ => Mono
		}
		Ok({ version, layer, kbps: listed, sample_rate, padded: Mpeg.field(third, Mpeg.padding_bits) == 1, mode })
	}

	## The samples per channel one frame holds.
	samples_per_frame : Model.MpegHeader -> U64
	samples_per_frame = |h| match (h.layer, h.version) {
		(Layer1, _) => 384
		(Layer2, _) | (Layer3, Mpeg1) => 1152
		(Layer3, _) => 576
	}

	## How many bytes the frame takes, header included. A layer I frame is
	## counted in 4-byte slots, so its padding adds 4.
	frame_len : Model.MpegHeader -> U64
	frame_len = |h| {
		pad = if (h.padded) 1 else 0
		bits_per_second = h.kbps * 1000
		match h.layer {
			Layer1 => (12 * bits_per_second // h.sample_rate + pad) * 4
			_ => Mpeg.samples_per_frame(h) // 8 * bits_per_second // h.sample_rate + pad
		}
	}

	## Whether two headers belong to one stream.
	same_stream : Model.MpegHeader, Model.MpegHeader -> Bool
	same_stream = |a, b| a.version == b.version and a.layer == b.layer and a.sample_rate == b.sample_rate

	## The first frame in `b`, and where it starts. A frame after bytes that
	## are not one starts a run of three: other data, PCM sound above all,
	## can hold two valid headers a frame apart by chance, and seldom three.
	first_frame : List(U8), Bool -> Try({ at : U64, header : Model.MpegHeader }, [NoFrame])
	first_frame = |b, whole| {
		var $from = 0
		while $from + Mpeg.header_len <= b.len() {
			{ at, header: h } = Mpeg.frame_from(b, $from, whole, |_| True)?
			if at == 0 or Mpeg.starts_frame(b, Mpeg.next_frame(b, at, h, whole), whole, h) return Ok({ at, header: h })
			$from = at + 1
		}
		Err(NoFrame)
	}

	## The first frame in `b` at or after `from` whose header `fits`, and
	## where it starts: a valid header followed by another of its stream
	## (see `follows`), or an info frame with a frame of its stream after it
	## (see `after_info`).
	frame_from : List(U8), U64, Bool, (Model.MpegHeader -> Bool) -> Try({ at : U64, header : Model.MpegHeader }, [NoFrame])
	frame_from = |b, from, whole, fits| {
		var $i = from
		while $i + Mpeg.header_len <= b.len() {
			match Mpeg.header(b, $i) {
				Ok(h) if fits(h) => {
					if Mpeg.follows(b, $i + Mpeg.frame_len(h), whole, h) return Ok({ at: $i, header: h })
					if Mpeg.info(b, $i, h).is_ok() and Mpeg.after_info(b, $i, h, whole).is_ok() return Ok({ at: $i, header: h })
				}
				_ => {}
			}
			$i = $i + 1
		}
		Err(NoFrame)
	}

	## Whether a frame of the stream `h` ends at `next`: the next header of
	## the stream starts there, or, when `whole`, `b` being all of the
	## audio, `b` ends there.
	follows : List(U8), U64, Bool, Model.MpegHeader -> Bool
	follows = |b, next, whole, h| match Mpeg.header(b, next) {
		Ok(n) => Mpeg.same_stream(h, n)
		Err(_) => whole and next == b.len()
	}

	## Whether a frame of the stream `h` starts at `i`, followed by another
	## (see `follows`).
	starts_frame : List(U8), U64, Bool, Model.MpegHeader -> Bool
	starts_frame = |b, i, whole, h| match Mpeg.header(b, i) {
		Ok(n) => Mpeg.same_stream(h, n) and Mpeg.follows(b, i + Mpeg.frame_len(n), whole, n)
		Err(_) => False
	}

	## Where the frame after the info frame at `at`, whose header is `h`,
	## starts: where its header says, or within another frame's length past
	## it, as Fraunhofer's VBRI frames run longer than their headers say.
	## The frame found there is followed by another of the stream.
	after_info : List(U8), U64, Model.MpegHeader, Bool -> Try(U64, [NoFrame])
	after_info = |b, at, h, whole| {
		len = Mpeg.frame_len(h)
		var $i = at + len
		while $i <= at + 2 * len and $i + Mpeg.header_len <= b.len() {
			if Mpeg.starts_frame(b, $i, whole, h) return Ok($i)
			$i = $i + 1
		}
		Err(NoFrame)
	}

	## Where the frame after the one at `at`, whose header is `h`, starts:
	## after an info frame, the frame `after_info` finds, else where the
	## header says.
	next_frame : List(U8), U64, Model.MpegHeader, Bool -> U64
	next_frame = |b, at, h, whole| match Mpeg.info(b, at, h) {
		Ok(_) => Mpeg.after_info(b, at, h, whole) ?? (at + Mpeg.frame_len(h))
		Err(_) => at + Mpeg.frame_len(h)
	}

	## A stream counted frame by frame, from the frame at `at` to the end of
	## `b`, which holds all of the audio. Each header read gives the next
	## frame's start, so the frames of a stream are counted without being
	## decoded. Where no header of the stream sits, the walk goes on at the
	## next frame `frame_from` finds and counts the bytes skipped; when there
	## is none, the rest is junk.
	walk : List(U8), U64, Model.MpegHeader -> Model.MpegWalk
	walk = |b, at, first| {
		var $pos = at
		var $frames = 0
		var $bytes = 0
		var $vbr = False
		var $skipped = 0
		while $pos < b.len() {
			match Mpeg.header(b, $pos) {
				Ok(h) if Mpeg.same_stream(first, h) => {
					len = Mpeg.frame_len(h)
					if $pos + len > b.len() return { frames: $frames, bytes: $bytes, vbr: $vbr, skipped: $skipped, tail: Cut(b.len() - $pos) }
					$frames = $frames + 1
					$bytes = $bytes + len
					$vbr = $vbr or h.kbps != first.kbps
					$pos = $pos + len
				}
				_ => match Mpeg.frame_from(b, $pos + 1, True, |h| Mpeg.same_stream(first, h)) {
					Ok({ at: next, .. }) => {
						$skipped = $skipped + (next - $pos)
						$pos = next
					}
					Err(_) => return { frames: $frames, bytes: $bytes, vbr: $vbr, skipped: $skipped, tail: Junk(b.len() - $pos) }
				}
			}
		}
		{ frames: $frames, bytes: $bytes, vbr: $vbr, skipped: $skipped, tail: Clean }
	}

	## The bit rates of the frames laid end to end in `b` from `at`, as far
	## as their headers are valid.
	bit_rates : List(U8), U64 -> List(U64)
	bit_rates = |b, at| {
		var $pos = at
		var $out = []
		while $pos + Mpeg.header_len <= b.len() {
			match Mpeg.header(b, $pos) {
				Ok(h) => {
					$out = $out.append(h.kbps)
					$pos = $pos + Mpeg.frame_len(h)
				}
				Err(_) => break
			}
		}
		$out
	}

	# Info frames

	## Where a layer III frame's data starts past its header: the side
	## information takes 32 bytes in an MPEG-1 frame, 17 in mono, and 17 or
	## 9 in MPEG-2 and 2.5. A Xing or Info frame starts its tag there.
	side_info_len : Model.MpegHeader -> U64
	side_info_len = |h| match (h.version, h.mode) {
		(Mpeg1, Mono) => 17
		(Mpeg1, _) => 32
		(_, Mono) => 9
		_ => 17
	}

	## A VBRI tag sits at a fixed place, 32 bytes past the header.
	vbri_at : U64
	vbri_at = 36

	## The Xing tag's flags: which of the frame count, byte count, seek
	## table and quality follow it, in that order, and their lengths.
	xing_bits : { frames : U64, bytes : U64, toc : U64, quality : U64 }
	xing_bits = { frames: 1, bytes: 2, toc: 4, quality: 8 }

	toc_len : U64
	toc_len = 100

	## What an info frame says: its kind, the frames after it and the bytes
	## of the stream it counts (the info frame included) when it gives them,
	## and from a LAME tag after it the encoder and the encoder delay and
	## padding.
	Info : { kind : Model.InfoFrame, frames : Model.Opt(U64), bytes : Model.Opt(U64), encoder : Model.Opt(Str), gap : Model.Opt(Model.Gap) }

	## The info frame starting at `at`, which holds `h`.
	info : List(U8), U64, Model.MpegHeader -> Try(Info, [NoInfo])
	info = |b, at, h| {
		xing_pos = at + Mpeg.header_len + Mpeg.side_info_len(h)
		vbri_pos = at + Mpeg.vbri_at
		tag = |pos| b.sublist({ start: pos, len: 4 })
		match (h.layer, tag(xing_pos), tag(vbri_pos)) {
			(Layer3, ['X', 'i', 'n', 'g'], _) => Ok(Mpeg.xing(b, at, Mpeg.frame_len(h), xing_pos, Xing))
			(Layer3, ['I', 'n', 'f', 'o'], _) => Ok(Mpeg.xing(b, at, Mpeg.frame_len(h), xing_pos, Info))
			# After the tag: a 2-byte version, delay and quality, then the byte
			# and frame counts.
			(_, _, ['V', 'B', 'R', 'I']) => Ok({ kind: Vbri, bytes: Known(Bytes.be32(b, vbri_pos + 10)), frames: Known(Bytes.be32(b, vbri_pos + 14)), encoder: Missing, gap: Missing })
			_ => Err(NoInfo)
		}
	}

	## A Xing or Info tag at `pos` in the frame of `len` bytes at `at`: a
	## flags word, then the fields it flags, then maybe a LAME tag.
	xing : List(U8), U64, U64, U64, Model.InfoFrame -> Info
	xing = |b, at, len, pos, kind| {
		flags = Bytes.be32(b, pos + 4)
		flagged = |bit| U64.bitwise_and(flags, bit) != 0
		fields = pos + 8
		frames_len = if (flagged(Mpeg.xing_bits.frames)) 4 else 0
		bytes_len = if (flagged(Mpeg.xing_bits.bytes)) 4 else 0
		toc_bytes = if (flagged(Mpeg.xing_bits.toc)) Mpeg.toc_len else 0
		quality_len = if (flagged(Mpeg.xing_bits.quality)) 4 else 0
		tag = Mpeg.lame(b, at, len, fields + frames_len + bytes_len + toc_bytes + quality_len)
		{
			kind,
			frames: if (flagged(Mpeg.xing_bits.frames)) Known(Bytes.be32(b, fields)) else Missing,
			bytes: if (flagged(Mpeg.xing_bits.bytes)) Known(Bytes.be32(b, fields + frames_len)) else Missing,
			encoder: tag.encoder,
			gap: tag.gap,
		}
	}

	## A LAME tag: the encoder in 9 characters, then 26 bytes of settings,
	## the encoder delay and padding among them, then a CRC-16 of the frame
	## up to it.
	encoder_len : U64
	encoder_len = 9

	gap_at : U64
	gap_at = 21

	tag_crc_at : U64
	tag_crc_at = 34

	## How many bytes of the info frame ffmpeg's LAME tag CRC covers: the
	## first 190, as LAME's does in an MPEG-1 stereo frame, wherever the CRC
	## sits, with the CRC's own bytes as 0 and 0 past the end of a shorter
	## frame.
	ffmpeg_crc_len : U64
	ffmpeg_crc_len = 190

	## Whether the CRC at `crc_at` holds for the info frame of `len` bytes at
	## `at`: over the frame up to it, as LAME writes it, or as ffmpeg does
	## (see `ffmpeg_crc_len`).
	crc_holds : List(U8), U64, U64, U64 -> Bool
	crc_holds = |b, at, len, crc_at| {
		if crc_at + 2 > b.len() return False
		stored = Bytes.be16(b, crc_at)
		if Mpeg.crc16(b.sublist({ start: at, len: crc_at - at })) == stored return True
		frame = b.sublist({ start: at, len: U64.min(len, Mpeg.ffmpeg_crc_len) })
		covered = frame.concat(List.repeat(0, Mpeg.ffmpeg_crc_len - frame.len()))
		own = crc_at - at
		blanked = covered.take_first(own).concat([0, 0]).concat(covered.drop_first(own + 2)).take_first(Mpeg.ffmpeg_crc_len)
		Mpeg.crc16(blanked) == stored
	}

	## The encoder a LAME tag at `pos` names, when its text is a name: it
	## starts with a letter and is printable, NUL bytes and trailing spaces
	## dropped. Writers other than LAME put their own name there (iTunes, or
	## ffmpeg's Lavc and Lavf). The delay and padding are read only when
	## the tag's CRC holds, in the info frame of `len` bytes at `at`.
	lame : List(U8), U64, U64, U64 -> { encoder : Model.Opt(Str), gap : Model.Opt(Model.Gap) }
	lame = |b, at, len, pos| {
		name = b.sublist({ start: pos, len: Mpeg.encoder_len }).drop_if(|x| x == 0)
		trimmed = Str.from_utf8_lossy(name).trim()
		named = match name {
			[first, ..] if (Bytes.is_upper(first) or (first >= 'a' and first <= 'z')) and name.all(Bytes.is_printable) => Known(trimmed)
			_ => Missing
		}
		crc_at = pos + Mpeg.tag_crc_at
		gap =
			if (named != Missing and Mpeg.crc_holds(b, at, len, crc_at))
				Known({ delay: Bytes.be24(b, pos + Mpeg.gap_at) // 4096, padding: Bytes.be24(b, pos + Mpeg.gap_at) % 4096 })
			else
				Missing
		{ encoder: named, gap }
	}

	## CRC-16 as the LAME tag uses it: polynomial 0x8005, bits reflected
	## (0xA001), starting from 0.
	crc16 : List(U8) -> U64
	crc16 = |d|
		d.fold(
			0,
			|crc, x| [0, 1, 2, 3, 4, 5, 6, 7].fold(
				U64.bitwise_xor(crc, x.to_u64()),
				|c, _| if (U64.bitwise_and(c, 1) == 1) U64.bitwise_xor(U64.shr_zf_wrap(c, 1), 0xA001) else U64.shr_zf_wrap(c, 1),
			),
		)

	# Streams

	## How many more or fewer bytes than its info frame counts a stream must
	## hold before it is taken as running past the count or ending short of
	## it: 1% of the count, at least 64 KB. Taggers and writers leave a few
	## kilobytes off either way.
	count_margin : U64 -> U64
	count_margin = |counted| U64.max(65536, counted // 100)

	## The lowest bit rate in kbps a frame can have (MPEG-2 and 2.5 layers
	## II and III). An info frame whose count averages less is broken.
	lowest_kbps : U64
	lowest_kbps = 8

	## How far into all of a stretch of audio its first frame is looked for,
	## past the zero bytes it starts with: as far as the host reads of a
	## stretch it sends the start of, room for the remnant of a tag with a
	## picture in it. Bytes that show no frame by then are taken as holding
	## no stream.
	search_len : U64
	search_len = 1_048_576

	## How many zero bytes `b` starts with: padding some writers leave after
	## the tags, before the first frame.
	zeros : List(U8) -> U64
	zeros = |b| {
		var $i = 0
		while $i < b.len() and Bytes.byte(b, $i) == 0 {
			$i = $i + 1
		}
		$i
	}

	## The stream whose first bytes are `b`, from `audio` bytes of audio,
	## or all of them when `reach` is `Whole`. The bytes before the first
	## frame aren't audio, and its search starts past the zero bytes.
	stream : U64, List(U8), Model.Reach -> Try(Model.MpegStream, [NoFrame])
	stream = |audio, b, reach| {
		lead = Mpeg.zeros(b)
		searched = match reach {
			Whole => b.sublist({ start: lead, len: Mpeg.search_len })
			Start => b.drop_first(lead)
		}
		{ at: found, header: first } = Mpeg.first_frame(searched, audio <= lead + searched.len())?
		at = lead + found
		bytes = Bytes.sat_sub(audio, at)
		# Decoders skip an info frame, which holds no sound, so a walk starts
		# at the frame after it.
		sound = Mpeg.next_frame(b, at, first, audio <= b.len())
		# With no info frame counting the frames, all of the audio is walked
		# when the host sent it, from `start`; else its size gives the length.
		uncounted = |encoder, start| match reach {
			Whole => { header: first, encoder, length: Walked(Mpeg.walk(b, start, first)) }
			Start => { header: first, encoder, length: Sized({ bytes, vbr: Mpeg.bit_rates(b, at).any(|r| r != first.kbps) }) }
		}
		match Mpeg.info(b, at, first) {
			# An info frame counting no frames, as some broken writers leave, says
			# nothing about the length.
			Ok({ kind, frames: Known(frames), bytes: counted_bytes, encoder, gap }) if frames > 0 => {
				# A byte count of 0, as some writers leave, is no count.
				counted = match counted_bytes {
					Known(n) if n > 0 => n
					_ => bytes
				}
				claim = { info: kind, frames, bytes: counted, gap }
				margin = Mpeg.count_margin(counted)
				if bytes <= counted + margin and bytes + margin >= counted return Ok({ header: first, encoder, length: Counted(claim) })
				# Audio clearly past the count, or short of it, is walked when the
				# host sent all of it; else its size gives the length.
				length = match reach {
					Whole => WalkedMiscounted({ bytes, walk: Mpeg.walk(b, sound, first), claim })
					Start => Miscounted({ bytes, claim })
				}
				Ok({ header: first, encoder, length })
			}
			Ok({ encoder, .. }) => Ok(uncounted(encoder, sound))
			Err(_) => Ok(uncounted(Missing, at))
		}
	}

	## The length of a stream, from the frames its info frame counts less
	## the encoder delay and padding, from the frames a walk counts, or else
	## from its size and bit rate.
	duration : Model.MpegStream -> Try(Model.Duration, [NoScale])
	duration = |s| {
		h = s.header
		match s.length {
			Counted(claim) => Mpeg.claimed(h, claim)
			Walked({ frames, .. }) | WalkedMiscounted({ walk: { frames, .. }, .. }) => Model.Duration.from(frames * Mpeg.samples_per_frame(h), h.sample_rate)
			Sized({ bytes, .. }) => Model.Duration.from(bytes * 8, h.kbps * 1000)
			Miscounted({ bytes, claim }) => Model.Duration.from(bytes * 8, Mpeg.claim_rate(h, claim))
		}
	}

	## The length an info frame counts in a stream whose frames have the
	## header `h`: its frames less the encoder delay and padding.
	claimed : Model.MpegHeader, Model.InfoCount -> Try(Model.Duration, [NoScale])
	claimed = |h, { frames, gap, .. }| {
		samples = frames * Mpeg.samples_per_frame(h)
		trimmed = match gap {
			Known({ delay, padding }) => Bytes.sat_sub(samples, delay + padding)
			Missing => samples
		}
		Model.Duration.from(trimmed, h.sample_rate)
	}

	## The bits per second of the audio an info frame counts, with the
	## frames of the stream `h`: its bytes over its frames' length, or the
	## frame's own rate when that is less than any frame can have. Its frames
	## are more than 0.
	claim_rate : Model.MpegHeader, Model.InfoCount -> U64
	claim_rate = |h, { frames, bytes, .. }| {
		rate = Mpeg.average_rate(bytes, frames, Mpeg.samples_per_frame(h), h.sample_rate)
		if (rate >= Mpeg.lowest_kbps * 1000) rate else h.kbps * 1000
	}

	## The bits per second of `bytes` holding `frames` frames of `samples`
	## samples at `sample_rate`. Generic over its number type, so that it
	## runs on `U64` here and on roc-star's `Solve.Uint` terms in
	## `fuzz/fuzz.roc`, which proves that it neither overflows nor divides by
	## zero for every count an info frame can give.
	average_rate : a, a, a, a -> a where [a.times : a, a -> a, a.div_trunc_by : a, a -> a, a.from_numeral : Numeral -> Try(a, [InvalidNumeral(Str)])]
	average_rate = |bytes, frames, samples, sample_rate| bytes * 8 * sample_rate // (frames * samples)

	## What a stream's info frame counts when the audio runs past it or ends
	## short of it, and by how many bytes of the audio's from the first
	## frame.
	miscount : Model.MpegStream -> Model.Opt({ claim : Model.InfoCount, off : [Past(U64), Short(U64)] })
	miscount = |s| match s.length {
		Miscounted({ bytes, claim }) | WalkedMiscounted({ bytes, claim, .. }) => {
			off = if (bytes > claim.bytes) Past(bytes - claim.bytes) else Short(claim.bytes - bytes)
			Known({ claim, off })
		}
		_ => Missing
	}

	## The bit rate in kbps: the average over the frames a walk counts, or
	## over those an info frame counts, else the first frame's. A constant
	## bit rate stream's Info frame gives its own rate, unless the average
	## differs by more than rounding: some writers (ffmpeg) put the Info
	## frame of a low bit rate stream in a frame of a higher one, for room.
	kbps : Model.MpegStream -> U64
	kbps = |s| {
		h = s.header
		average = |frames, counted| match Model.Duration.from(frames * Mpeg.samples_per_frame(h), h.sample_rate).map_ok(|d| Model.Duration.kbps(d, counted)) {
			Ok(Known(n)) if n >= Mpeg.lowest_kbps => n
			_ => h.kbps
		}
		constant = |frames, counted| {
			mean = average(frames, counted)
			if (U64.max(mean, h.kbps) - U64.min(mean, h.kbps) > Mpeg.kbps_rounding) mean else h.kbps
		}
		match s.length {
			Sized(_) => h.kbps
			Counted({ info: Info, frames, bytes, .. }) | Miscounted({ claim: { info: Info, frames, bytes, .. }, .. }) => constant(frames, bytes)
			Counted({ frames, bytes, .. }) | Miscounted({ claim: { frames, bytes, .. }, .. }) => average(frames, bytes)
			Walked({ frames, bytes, .. }) | WalkedMiscounted({ walk: { frames, bytes, .. }, .. }) => average(frames, bytes)
		}
	}

	## How far a constant bit rate stream's average may differ from its
	## frames' own rate, in kbps: padding and rounding to the nearest.
	kbps_rounding : U64
	kbps_rounding = 1

	## Whether the bit rate varies: an info frame says so by its kind (LAME
	## names it Info in a constant bit rate stream), a stream without one by
	## its first frames, or a walk by all of them.
	vbr : Model.MpegStream -> Bool
	vbr = |s| match s.length {
		Counted({ info: kind, .. }) | Miscounted({ claim: { info: kind, .. }, .. }) => kind != Info
		Sized({ vbr: varies, .. }) | Walked({ vbr: varies, .. }) | WalkedMiscounted({ walk: { vbr: varies, .. }, .. }) => varies
	}
}

## A frame header: MPEG-1 layer III, 128 kbps, 44.1 kHz, joint stereo.
header_128 : List(U8)
header_128 = [0xFF, 0xFB, 0x90, 0x40]

## `n` frames of that header, each 417 bytes.
frames_128 : U64 -> List(U8)
frames_128 = |n| List.repeat(header_128.concat(List.repeat(0, 413)), n).join()

be32_bytes : U64 -> List(U8)
be32_bytes = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())

## The start of a 128 kbps frame, padded to the frame's length.
to_frame : List(U8) -> List(U8)
to_frame = |start| start.concat(List.repeat(0, Bytes.sat_sub(417, start.len())))

## A frame's header and side information followed by a tag, padded to the
## frame's length.
info_frame : List(U8), U64, List(U8) -> List(U8)
info_frame = |head, side, tag| to_frame(head.concat(List.repeat(0, side)).concat(tag))

## A LAME tag naming `encoder`, with a delay of 576 and padding of 1000,
## and its CRC over the frame so far.
with_lame : List(U8), Str -> List(U8)
with_lame = |before, encoder| {
	name = encoder.to_utf8().concat(List.repeat(' ', 9)).take_first(9)
	# 12 bits of delay (576 = 0x240), 12 of padding (1000 = 0x3E8).
	settings = List.repeat(0, 12).concat([0x24, 0x03, 0xE8]).concat(List.repeat(0, 10))
	upto = before.concat(name).concat(settings)
	crc = Mpeg.crc16(upto)
	upto.concat([(crc // 256).to_u8_wrap(), (crc % 256).to_u8_wrap()])
}

# Headers: reserved fields are refused; frame lengths follow the layer and version.
expect {
	h = Mpeg.header(header_128, 0)
	h == Ok({ version: Mpeg1, layer: Layer3, kbps: 128, sample_rate: 44100, padded: False, mode: JointStereo })
		and h.map_ok(Mpeg.frame_len) == Ok(417)
		and Mpeg.header([0xFF, 0xFB, 0xF0, 0x40], 0).is_err()
		and Mpeg.header([0xFF, 0xFB, 0x9C, 0x40], 0).is_err()
		and Mpeg.header([0xFF, 0xFB, 0x90, 0x42], 0).is_err()
		and Mpeg.header([0xFF, 0xF9, 0x90, 0x40], 0).is_err()
		and Mpeg.header([0xFF, 0xFB, 0x00, 0x40], 0).is_err()
}

# MPEG-2 and MPEG-2.5 layer III halve the samples per frame and the rates.
expect {
	v2 = Mpeg.header([0xFF, 0xF3, 0x84, 0xC0], 0)
	v25 = Mpeg.header([0xFF, 0xE3, 0x84, 0xC0], 0)
	v2 == Ok({ version: Mpeg2, layer: Layer3, kbps: 64, sample_rate: 24000, padded: False, mode: Mono })
		and v2.map_ok(Mpeg.frame_len) == Ok(192)
		and v2.map_ok(Mpeg.samples_per_frame) == Ok(576)
		and v25.map_ok(|h| h.sample_rate) == Ok(12000)
		and v25.map_ok(Mpeg.frame_len) == Ok(384)
}

# A frame counts only when the next header follows it: a stray sync in junk
# before the audio is skipped.
expect {
	junk = [0, 0xFF, 0xFB, 0x90, 0x40, 0, 0]
	b = junk.concat(frames_128(3))
	Mpeg.first_frame(b, False).map_ok(|f| f.at) == Ok(junk.len())
		and Mpeg.first_frame(junk, False).is_err()
}

## Two frames, and three, after three bytes that are not a frame, then
## zeros.
two_after_junk : List(U8)
two_after_junk = [1, 2, 3].concat(frames_128(2)).concat(List.repeat(0, 500))

three_after_junk : List(U8)
three_after_junk = [1, 2, 3].concat(frames_128(3)).concat(List.repeat(0, 500))

# After bytes that are not a frame, two headers a frame apart are not yet a
# stream.
expect Mpeg.first_frame(two_after_junk, False).is_err()

# Three in a row are.
expect Mpeg.first_frame(three_after_junk, False).map_ok(|f| f.at) == Ok(3)

# At the start, two frames are a stream.
expect Mpeg.first_frame(frames_128(2).concat(List.repeat(0, 500)), False).map_ok(|f| f.at) == Ok(0)

# Constant bit rate frames with no info frame: the length comes from the size.
expect {
	audio = frames_128(100)
	s = Mpeg.stream(audio.len(), audio, Start)
	s.map_ok(|x| x.length) == Ok(Sized({ bytes: 41700, vbr: False }))
		and s.map_ok(Mpeg.kbps) == Ok(128)
		and s.map_ok(|x| x.header.mode) == Ok(JointStereo)
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(2606))
}

# Frames whose bit rates differ, with no info frame, are variable.
expect {
	other = [0xFF, 0xFB, 0xA0, 0x40].concat(List.repeat(0, 518))
	audio = frames_128(2).concat(other).concat(frames_128(2))
	Mpeg.stream(audio.len(), audio, Start).map_ok(Mpeg.vbr) == Ok(True)
}

# A Xing frame with a LAME tag: frames and bytes from it, the delay and
# padding taken off the length, the average bit rate from the byte count.
expect {
	xing = "Xing".to_utf8().concat(be32_bytes(15)).concat(be32_bytes(1000)).concat(be32_bytes(4_000_000)).concat(List.repeat(0, 104))
	b = to_frame(with_lame(header_128.concat(List.repeat(0, 32)).concat(xing), "LAME3.100")).concat(frames_128(4))
	s = Mpeg.stream(4_000_000, b, Start)
	s.map_ok(|x| x.length) == Ok(Counted({ info: Xing, frames: 1000, bytes: 4_000_000, gap: Known({ delay: 576, padding: 1000 }) }))
		and s.map_ok(|x| x.encoder) == Ok(Known("LAME3.100"))
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(26087))
		and s.map_ok(Mpeg.kbps) == Ok(1225)
		and s.map_ok(Mpeg.vbr) == Ok(True)
}

# An info frame that counts no frames gives no length: the size does.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(1)).concat(be32_bytes(0))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	s = Mpeg.stream(b.len(), b, Start)
	s.map_ok(|x| x.length) == Ok(Sized({ bytes: b.len(), vbr: False }))
}

# An info frame whose byte count is 0 counts its frames over all the audio.
expect {
	tag = "Xing".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(500)).concat(be32_bytes(0))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	s = Mpeg.stream(200_000, b, Start)
	s.map_ok(|x| x.length) == Ok(Counted({ info: Xing, frames: 500, bytes: 200_000, gap: Missing }))
}

# A LAME tag whose CRC doesn't hold still names the encoder, but its delay
# and padding aren't trusted.
expect {
	tag = with_lame([], "LAME3.99r")
	broken = tag.drop_last(1).append(0)
	Mpeg.lame(tag, 0, tag.len(), 0) == { encoder: Known("LAME3.99r"), gap: Known({ delay: 576, padding: 1000 }) }
		and Mpeg.lame(broken, 0, tag.len(), 0) == { encoder: Known("LAME3.99r"), gap: Missing }
		and Mpeg.lame([0xFF, 0xFB, 0x60, 0x6C, 0, 0, 0, 0, 0], 0, 9, 0).encoder == Missing
}

# An Info frame is LAME's name for a constant bit rate stream's info frame.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(1)).concat(be32_bytes(500))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	s = Mpeg.stream(208_917, b, Start)
	s.map_ok(|x| x.length) == Ok(Counted({ info: Info, frames: 500, bytes: 208_917, gap: Missing }))
		and s.map_ok(Mpeg.vbr) == Ok(False)
		and s.map_ok(Mpeg.kbps) == Ok(128)
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(13061))
}

# An Info frame in a frame of a higher bit rate than the stream's, as ffmpeg
# writes for low bit rates, gives the average over what it counts.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(1000)).concat(be32_bytes(208_500))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	Mpeg.stream(208_500, b, Start).map_ok(Mpeg.kbps) == Ok(64)
}

# A VBRI tag sits 32 bytes past the header, in any layer or version.
expect {
	vbri = "VBRI".to_utf8().concat([0, 1, 0, 0, 0, 0]).concat(be32_bytes(2_000_000)).concat(be32_bytes(800))
	b = info_frame(header_128, 32, vbri).concat(frames_128(3))
	Mpeg.stream(2_000_000, b, Start).map_ok(|x| x.length) == Ok(Counted({ info: Vbri, frames: 800, bytes: 2_000_000, gap: Missing }))
}

## A VBRI frame running 104 bytes past the length its header gives, then
## three frames.
vbri_long : List(U8)
vbri_long = {
	vbri = "VBRI".to_utf8().concat([0, 1, 0, 0, 0, 0]).concat(be32_bytes(2_000_000)).concat(be32_bytes(800))
	info_frame(header_128, 32, vbri).concat(List.repeat(0, 104)).concat(frames_128(3))
}

# A Fraunhofer VBRI frame runs longer than its header says: it is the first
# frame all the same.
expect Mpeg.stream(2_000_000, vbri_long, Start).map_ok(|x| x.length) == Ok(Counted({ info: Vbri, frames: 800, bytes: 2_000_000, gap: Missing }))

# The frame after it is found where it starts.
expect Mpeg.header(vbri_long, 0).map_ok(|h| Mpeg.after_info(vbri_long, 0, h, False)) == Ok(Ok(521))

# Mono MPEG-2 puts the Xing tag 9 bytes past the header.
expect {
	head = [0xFF, 0xF3, 0x84, 0xC0]
	frame = |tag| {
		start = head.concat(List.repeat(0, 9)).concat(tag)
		start.concat(List.repeat(0, Bytes.sat_sub(192, start.len())))
	}
	b = frame("Xing".to_utf8().concat(be32_bytes(1)).concat(be32_bytes(250))).concat(List.repeat(frame([]), 3).join())
	s = Mpeg.stream(b.len(), b, Start)
	s.map_ok(|x| x.length) == Ok(Counted({ info: Xing, frames: 250, bytes: b.len(), gap: Missing }))
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(6000))
}

# Audio well past what the info frame counts, as when two files are joined,
# is estimated from its size at the info frame's average bit rate.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(1000)).concat(be32_bytes(417_000))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	s = Mpeg.stream(834_000, b, Start)
	s.map_ok(|x| x.length) == Ok(Miscounted({ bytes: 834_000, claim: { info: Info, frames: 1000, bytes: 417_000, gap: Missing } }))
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(52245))
}

# A few kilobytes more than the count is within the margin.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(1000)).concat(be32_bytes(417_000))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	Mpeg.stream(430_000, b, Start).map_ok(|x| x.length) == Ok(Counted({ info: Info, frames: 1000, bytes: 417_000, gap: Missing }))
}

# Counts as large as the fields hold don't overflow, and a count averaging
# less than any bit rate gives way to the frame's own rate.
expect {
	tag = "Xing".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(0xFFFFFFFF)).concat(be32_bytes(1))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	s = Mpeg.stream(0xFFFFFFFFFF, b, Start)
	s.map_ok(|x| x.length) == Ok(Miscounted({ bytes: 0xFFFFFFFFFF, claim: { info: Xing, frames: 0xFFFFFFFF, bytes: 1, gap: Missing } }))
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(68_719_476_736))
		and s.map_ok(Mpeg.kbps) == Ok(128)
}

## `n` frames of the header `head`, each `len` bytes.
frames_of : List(U8), U64, U64 -> List(U8)
frames_of = |head, len, n| List.repeat(head.concat(List.repeat(0, len - head.len())), n).join()

## What walking all of `b` from its first frame finds.
walked : List(U8) -> Try(Model.MpegLength, [NoFrame])
walked = |b| Mpeg.stream(b.len(), b, Whole).map_ok(|s| s.length)

# A constant bit rate stream with all of its audio sent is counted frame by
# frame: the exact length, and the average bit rate its frames take.
expect {
	audio = frames_128(100)
	s = Mpeg.stream(audio.len(), audio, Whole)
	s.map_ok(|x| x.length) == Ok(Walked({ frames: 100, bytes: 41700, vbr: False, skipped: 0, tail: Clean }))
		and s.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(2612))
		and s.map_ok(Mpeg.kbps) == Ok(128)
}

# Frames at 160 kbps among 128 kbps ones make a walked stream variable, its
# bit rate the average of all of them.
expect {
	faster = frames_of([0xFF, 0xFB, 0xA0, 0x40], 522, 2)
	audio = frames_128(3).concat(faster).concat(frames_128(3))
	s = Mpeg.stream(audio.len(), audio, Whole)
	s.map_ok(|x| x.length) == Ok(Walked({ frames: 8, bytes: 3546, vbr: True, skipped: 0, tail: Clean }))
		and s.map_ok(Mpeg.vbr) == Ok(True)
		and s.map_ok(Mpeg.kbps) == Ok(136)
}

# A padded frame is a byte longer, and the walk steps over it.
expect {
	padded = frames_of([0xFF, 0xFB, 0x92, 0x40], 418, 1)
	audio = padded.concat(frames_128(1)).concat(padded).concat(frames_128(1))
	walked(audio) == Ok(Walked({ frames: 4, bytes: 1670, vbr: False, skipped: 0, tail: Clean }))
}

# Mono MPEG-2 and MPEG-2.5 layer III frames hold 576 samples, at 24 and
# 12 kHz.
expect {
	v2 = frames_of([0xFF, 0xF3, 0x84, 0xC0], 192, 10)
	v25 = frames_of([0xFF, 0xE3, 0x84, 0xC0], 384, 10)
	length = |b| Mpeg.stream(b.len(), b, Whole).map_ok(|s| Mpeg.duration(s).map_ok(Model.Duration.millis))
	walked(v2) == Ok(Walked({ frames: 10, bytes: 1920, vbr: False, skipped: 0, tail: Clean }))
		and length(v2) == Ok(Ok(240))
		and walked(v25) == Ok(Walked({ frames: 10, bytes: 3840, vbr: False, skipped: 0, tail: Clean }))
		and length(v25) == Ok(Ok(480))
}

# A broken frame and a run of junk in the middle are skipped to the next
# frame followed by another, and counted. The header in the junk has no
# frame after it.
expect {
	broken = List.repeat(0, 417)
	junk = List.repeat(0, 10).concat(header_128).concat(List.repeat(0, 86))
	audio = frames_128(3).concat(broken).concat(frames_128(3)).concat(junk).concat(frames_128(2))
	walked(audio) == Ok(Walked({ frames: 8, bytes: 3336, vbr: False, skipped: 517, tail: Clean }))
}

# The end of the audio: a frame cut short, or bytes that hold no frame.
expect {
	cut = frames_128(4).concat(header_128).concat(List.repeat(0, 200))
	junk = frames_128(4).concat(List.repeat(0x20, 50))
	walked(cut) == Ok(Walked({ frames: 4, bytes: 1668, vbr: False, skipped: 0, tail: Cut(204) }))
		and walked(junk) == Ok(Walked({ frames: 4, bytes: 1668, vbr: False, skipped: 0, tail: Junk(50) }))
}

## An Info frame that counts nothing, then three frames.
counts_nothing : List(U8)
counts_nothing = info_frame(header_128, 32, "Info".to_utf8().concat(be32_bytes(0)))

# An info frame that counts nothing is not audio: the walk starts at the
# frame after it.
expect walked(counts_nothing.concat(frames_128(3))) == Ok(Walked({ frames: 3, bytes: 1251, vbr: False, skipped: 0, tail: Clean }))

# Also when the info frame runs longer than its header says.
expect walked(counts_nothing.concat(List.repeat(0, 50)).concat(frames_128(3))) == Ok(Walked({ frames: 3, bytes: 1251, vbr: False, skipped: 0, tail: Clean }))

# A stream with an info frame counting its frames isn't walked.
expect {
	tag = "Info".to_utf8().concat(be32_bytes(1)).concat(be32_bytes(500))
	b = info_frame(header_128, 32, tag).concat(frames_128(3))
	walked(b) == Ok(Counted({ info: Info, frames: 500, bytes: b.len(), gap: Missing }))
}

# All of a stretch is searched for its first frame only as far as the host
# reads of its start, so a stray sync deep in other data is no stream.
expect {
	far = [1].concat(List.repeat(0, Mpeg.search_len)).concat(frames_128(3))
	near = List.repeat(0, 1000).concat(frames_128(3))
	walked(far).is_err() and walked(near) == Ok(Walked({ frames: 3, bytes: 1251, vbr: False, skipped: 0, tail: Clean }))
}

# The search starts past the zero bytes a stretch starts with.
expect walked(List.repeat(0, Mpeg.search_len + 1000).concat(frames_128(3))) == Ok(Walked({ frames: 3, bytes: 1251, vbr: False, skipped: 0, tail: Clean }))

# Zero bytes before the first frame are not audio.
expect Mpeg.stream(5000, List.repeat(0, 1000).concat(frames_128(3)), Start).map_ok(|s| s.length) == Ok(Sized({ bytes: 4000, vbr: False }))

## An Info frame counting 10 frames of 417 bytes, the info frame among
## them, then 300 frames: audio well past the count.
past_count : List(U8)
past_count = {
	tag = "Info".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(10)).concat(be32_bytes(4170))
	info_frame(header_128, 32, tag).concat(frames_128(300))
}

## What that Info frame counts.
past_claim : Model.InfoCount
past_claim = { info: Info, frames: 10, bytes: 4170, gap: Missing }

## That stream, sent whole and as its start.
past_whole : Try(Model.MpegStream, [NoFrame])
past_whole = Mpeg.stream(past_count.len(), past_count, Whole)

past_start : Try(Model.MpegStream, [NoFrame])
past_start = Mpeg.stream(past_count.len(), past_count, Start)

# Audio past its info frame, sent whole, is walked from the frame after the
# info frame, keeping what the info frame counts.
expect past_whole.map_ok(|x| x.length) == Ok(WalkedMiscounted({ bytes: past_count.len(), walk: { frames: 300, bytes: 125_100, vbr: False, skipped: 0, tail: Clean }, claim: past_claim }))

# Its length is the walk's.
expect past_whole.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(7837))

# Its bit rate is the walk's average.
expect past_whole.map_ok(Mpeg.kbps) == Ok(128)

# The bytes past the count are all of the audio's less those it counts.
expect past_whole.map_ok(Mpeg.miscount) == Ok(Known({ claim: past_claim, off: Past(121_347) }))

# Sent as its start, the stream keeps the audio's size and the count.
expect past_start.map_ok(|x| x.length) == Ok(Miscounted({ bytes: past_count.len(), claim: past_claim }))

# Its length is estimated at the info frame's average bit rate.
expect past_start.map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(7863))

# The bytes past the count are the same as from the walk.
expect past_start.map_ok(Mpeg.miscount) == Ok(Known({ claim: past_claim, off: Past(121_347) }))

## That stream with a run of junk among the frames past the count, and
## junk after them.
past_junk : List(U8)
past_junk = past_count.concat(List.repeat(0x20, 100)).concat(frames_128(150)).concat(List.repeat(0x20, 7))

# A run of junk in the audio past the count is skipped and counted.
expect Mpeg.stream(past_junk.len(), past_junk, Whole).map_ok(|x| x.length) == Ok(WalkedMiscounted({ bytes: past_junk.len(), walk: { frames: 450, bytes: 187_650, vbr: False, skipped: 100, tail: Junk(7) }, claim: past_claim }))

# The bytes past the count take it in.
expect Mpeg.stream(past_junk.len(), past_junk, Whole).map_ok(Mpeg.miscount) == Ok(Known({ claim: past_claim, off: Past(past_junk.len() - 4170) }))

## A 128 kbps header.
plain_header : Model.MpegHeader
plain_header = { version: Mpeg1, layer: Layer3, kbps: 128, sample_rate: 44100, padded: False, mode: JointStereo }

# The length an info frame counts: its frames.
expect Mpeg.claimed(plain_header, past_claim).map_ok(Model.Duration.millis) == Ok(261)

# Less the encoder delay and padding a LAME tag gives.
expect Mpeg.claimed(plain_header, { ..past_claim, gap: Known({ delay: 576, padding: 1000 }) }).map_ok(Model.Duration.millis) == Ok(225)

## An Info frame counting 1000 frames of 417 bytes, then only 300 frames:
## audio well short of the count, as in a cut download.
short_count : List(U8)
short_count = {
	tag = "Info".to_utf8().concat(be32_bytes(3)).concat(be32_bytes(1000)).concat(be32_bytes(417_000))
	info_frame(header_128, 32, tag).concat(frames_128(300))
}

short_claim : Model.InfoCount
short_claim = { info: Info, frames: 1000, bytes: 417_000, gap: Missing }

# Audio clearly short of what its info frame counts keeps the audio's size
# and the count.
expect Mpeg.stream(short_count.len(), short_count, Start).map_ok(|x| x.length) == Ok(Miscounted({ bytes: short_count.len(), claim: short_claim }))

# Its length is estimated from its size at the info frame's average bit
# rate.
expect Mpeg.stream(short_count.len(), short_count, Start).map_ok(|x| Mpeg.duration(x).map_ok(Model.Duration.millis)) == Ok(Ok(7863))

# The bytes short of the count are those it counts less the audio's.
expect Mpeg.stream(short_count.len(), short_count, Start).map_ok(Mpeg.miscount) == Ok(Known({ claim: short_claim, off: Short(417_000 - short_count.len()) }))

# Sent whole, it is walked.
expect Mpeg.stream(short_count.len(), short_count, Whole).map_ok(|x| x.length) == Ok(WalkedMiscounted({ bytes: short_count.len(), walk: { frames: 300, bytes: 125_100, vbr: False, skipped: 0, tail: Clean }, claim: short_claim }))

# A header whose frame would end a few bytes before the end of all of the
# audio, with nothing after it, is junk, not a last frame.
expect {
	lone = [1, 2, 3, 4, 5].concat(header_128).concat(List.repeat(0, 415))
	walked(frames_128(3).concat(lone)) == Ok(Walked({ frames: 3, bytes: 1251, vbr: False, skipped: 0, tail: Junk(424) }))
}

## A mono MPEG-1 Info frame with a LAME tag as ffmpeg writes it, naming
## Lavc, with a delay of 576 and padding of 1000: its CRC over the first
## 190 bytes of the frame, the CRC's own bytes as 0.
ffmpeg_mono : List(U8)
ffmpeg_mono = {
	head = [0xFF, 0xFB, 0x90, 0xC0].concat(List.repeat(0, 17)).concat("Info".to_utf8()).concat(be32_bytes(3)).concat(be32_bytes(100)).concat(be32_bytes(41_700))
	settings = List.repeat(0, 12).concat([0x24, 0x03, 0xE8]).concat(List.repeat(0, 10))
	before = head.concat("Lavc63.24".to_utf8()).concat(settings)
	crc = Mpeg.crc16(to_frame(before).take_first(Mpeg.ffmpeg_crc_len))
	to_frame(before.concat([(crc // 256).to_u8_wrap(), (crc % 256).to_u8_wrap()]))
}

# ffmpeg's LAME tag CRC holds, so its delay and padding are read.
expect Mpeg.header(ffmpeg_mono, 0).map_ok(|h| Mpeg.info(ffmpeg_mono, 0, h).map_ok(|i| i.gap)) == Ok(Ok(Known({ delay: 576, padding: 1000 })))
