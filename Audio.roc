## Reads what the host sends about a file's audio into a typed audio
## record, and writes it out as JSON for the host.
##
## The host sends one part, or with --deep one for each stretch of audio
## between the tags. A part is the count of audio bytes it stands for (8
## bytes, big-endian), the length of the bytes that follow (4 bytes,
## big-endian), a byte that is 1 when they are all of the stretch, as
## --deep sends an MPEG stream, then those bytes: a FLAC file's metadata, an
## MP4 file's moov box, or the first kilobytes of an MPEG stream.

import Bytes
import Flac
import JsonOut
import Model
import Mp4
import Mpeg

Audio :: [].{

	## The length of a part's header: the audio byte count, the length and
	## the reach byte, which is the last of them.
	part_header : U64
	part_header = 13

	whole_byte : U8
	whole_byte = 1

	## The containers of PCM sound, by the four characters a file starts
	## with and the four after its size: WAVE in RIFF or RF64, AIFF and
	## AIFC in an IFF FORM. Their sound is not read, and holds valid MPEG
	## headers by chance.
	pcm_forms : List((Str, Str))
	pcm_forms = [("RIFF", "WAVE"), ("RF64", "WAVE"), ("FORM", "AIFF"), ("FORM", "AIFC")]

	## The WAVE format tags of MPEG audio, layers I and II and layer III: a
	## WAV file holding it is read as MPEG audio.
	wave_mpeg : List(U64)
	wave_mpeg = [0x50, 0x55]

	## Where a WAV file's first chunk starts, past "RIFF", its size and
	## "WAVE", and the length of a chunk's header, its four characters and
	## its size.
	first_chunk : U64
	first_chunk = 12

	chunk_header : U64
	chunk_header = 8

	## The format tag in the "fmt " chunk of the WAV file `b` starts, its
	## chunks walked from the first as far as `b` holds them. A chunk's
	## data is padded to an even length.
	wave_format : List(U8) -> Try(U64, [NoFormat])
	wave_format = |b| {
		var $pos = Audio.first_chunk
		while $pos + Audio.chunk_header + 2 <= b.len() {
			if b.sublist({ start: $pos, len: 4 }) == "fmt ".to_utf8() return Ok(Bytes.le16(b, $pos + Audio.chunk_header))
			size = Bytes.le32(b, $pos + 4)
			$pos = $pos + Audio.chunk_header + size + size % 2
		}
		Err(NoFormat)
	}

	## Whether `b` starts a WAV file of sound that isn't MPEG, or an AIFF
	## file.
	is_pcm : List(U8) -> Bool
	is_pcm = |b| {
		kind = b.take_first(4)
		contained = Audio.pcm_forms.any(|(k, form)| kind == k.to_utf8() and b.sublist({ start: 8, len: 4 }) == form.to_utf8())
		contained and (kind == "FORM".to_utf8() or Audio.wave_format(b).map_ok(|tag| !Audio.wave_mpeg.contains(tag)) ?? True)
	}

	## The JSON for a file's audio, or "" when nothing in it can be read.
	parse : List(U8) -> Str
	parse = |input| match Audio.read(input) {
		Ok(audio) => Audio.to_json(audio)
		Err(_) => ""
	}

	## One part: the audio bytes it stands for, the bytes sent, and how much
	## of the audio they hold.
	Part : { audio : U64, bytes : List(U8), reach : Model.Reach }

	## The parts laid end to end in the input. A part cut short keeps the
	## bytes that came.
	parts : List(U8) -> List(Part)
	parts = |input| {
		var $pos = 0
		var $out = []
		while $pos + Audio.part_header <= input.len() {
			start = $pos + Audio.part_header
			len = Bytes.be32(input, $pos + 8)
			reach = if (Bytes.byte(input, start - 1) == Audio.whole_byte) Whole else Start
			$out = $out.append({ audio: Bytes.be64(input, $pos), bytes: input.sublist({ start, len }), reach })
			$pos = start + len
		}
		$out
	}

	## A file's audio, by the magic its first part starts with: FLAC
	## metadata, an MP4 moov box (whose type follows its 4-byte size), none
	## in a WAV or AIFF file, or else MPEG streams, of which those holding a
	## frame count.
	read : List(U8) -> Try(Model.Audio, [NoAudio])
	read = |input| match Audio.parts(input) {
		[{ bytes, .. }, ..] if Audio.is_pcm(bytes) => Err(NoAudio)
		[{ audio, bytes, .. }] if bytes.starts_with(Flac.magic) => Flac.audio(bytes, audio).map_ok(|f| FlacStream(f)).map_err(|_| NoAudio)
		[{ bytes, .. }] if bytes.sublist({ start: 4, len: 4 }) == Mp4.moov_type => Mp4.audio(bytes).map_ok(|t| Mp4Track(t)).map_err(|_| NoAudio)
		found => match found.keep_oks(|p| Mpeg.stream(p.audio, p.bytes, p.reach)) {
			[] => Err(NoAudio)
			[one] => Ok(Mpeg(one))
			[first, second, .. as rest] => Ok(Joined({ first, second, rest }))
		}
	}

	# JSON

	to_json : Model.Audio -> Str
	to_json = |audio| match audio {
		Mpeg(s) => JsonOut.obj(Audio.stream_pairs(s))
		Joined({ first, second, rest }) => Audio.joined_json([first, second].concat(rest))
		Mp4Track(t) => Audio.track_json(t)
		FlacStream(f) => Audio.flac_json(f)
	}

	## A number's key and value, or nothing when it is missing.
	known_num : Str, Model.Opt(U64) -> List((Str, Str))
	known_num = |key, n| match n {
		Known(v) => [(key, JsonOut.num(v))]
		Missing => []
	}

	known_str : Str, Model.Opt(Str) -> List((Str, Str))
	known_str = |key, s| match s {
		Known(v) => [(key, JsonOut.str(v))]
		Missing => []
	}

	## A length in milliseconds, when it has one.
	millis : Try(Model.Duration, [NoScale]) -> Model.Opt(U64)
	millis = |d| match d {
		Ok(length) => Known(Model.Duration.millis(length))
		Err(_) => Missing
	}

	## The format an MPEG layer's files go by.
	format_name : Model.MpegLayer -> Str
	format_name = |layer| match layer {
		Layer1 => "mp1"
		Layer2 => "mp2"
		Layer3 => "mp3"
	}

	## "MPEG-1 Layer III", and so on.
	version_name : Model.MpegHeader -> Str
	version_name = |h| {
		version = match h.version {
			Mpeg1 => "MPEG-1"
			Mpeg2 => "MPEG-2"
			Mpeg25 => "MPEG-2.5"
		}
		layer = match h.layer {
			Layer1 => "I"
			Layer2 => "II"
			Layer3 => "III"
		}
		"${version} Layer ${layer}"
	}

	mode_name : Model.ChannelMode -> Str
	mode_name = |mode| match mode {
		Stereo => "stereo"
		JointStereo => "joint stereo"
		DualChannel => "dual channel"
		Mono => "mono"
	}

	channels : Model.ChannelMode -> U64
	channels = |mode| if (mode == Mono) 1 else 2

	## The audio bytes a stream covers.
	stream_bytes : Model.MpegStream -> U64
	stream_bytes = |s| match s.length {
		Counted({ bytes, .. }) | Sized({ bytes, .. }) | Walked({ bytes, .. }) | Miscounted({ bytes, .. }) | WalkedMiscounted({ walk: { bytes, .. }, .. }) => bytes
	}

	## Where an MPEG stream's numbers come from: its info frame, its frames
	## counted, or its size; with an info frame that counts less than the
	## audio holds, what it counts, the length that gives and the bytes of
	## audio past them; and with frames counted, the bytes in it that are not
	## frames.
	stream_pairs : Model.MpegStream -> List((Str, Str))
	stream_pairs = |s| {
		h = s.header
		frames = match s.length {
			Counted({ frames: n, .. }) | Walked({ frames: n, .. }) | WalkedMiscounted({ walk: { frames: n, .. }, .. }) => Known(n)
			_ => Missing
		}
		how = match s.length {
			Counted(_) => "xing"
			Walked(_) | WalkedMiscounted(_) => "counted"
			_ => "estimate"
		}
		info_frame = match Mpeg.miscount(s) {
			Known({ claim, off }) => {
				by = match off {
					Past(n) => ("bytes_past", JsonOut.num(n))
					Short(n) => ("bytes_short", JsonOut.num(n))
				}
				counts = [("frames", JsonOut.num(claim.frames)), ("bytes", JsonOut.num(claim.bytes))]
					.concat(Audio.known_num("duration_ms", Audio.millis(Mpeg.claimed(h, claim))))
					.append(by)
				[("info_frame", JsonOut.obj(counts))]
			}
			Missing => []
		}
		besides = match s.length {
			Walked({ skipped, tail, .. }) | WalkedMiscounted({ walk: { skipped, tail, .. }, .. }) => Audio.not_frames(skipped, tail)
			_ => []
		}
		[
			("format", JsonOut.str(Audio.format_name(h.layer))),
			("version", JsonOut.str(Audio.version_name(h))),
			("sample_rate", JsonOut.num(h.sample_rate)),
			("channels", JsonOut.num(Audio.channels(h.mode))),
			("mode", JsonOut.str(Audio.mode_name(h.mode))),
			("bitrate", JsonOut.num(Mpeg.kbps(s))),
			("vbr", JsonOut.bool(Mpeg.vbr(s))),
		]
			.concat(Audio.known_num("frames", frames))
			.concat(Audio.known_num("duration_ms", Audio.millis(Mpeg.duration(s))))
			.concat(Audio.known_str("encoder", s.encoder))
			.concat([("how", JsonOut.str(how))])
			.concat(info_frame)
			.concat(besides)
	}

	## The bytes of a walked stream that are not its frames: those skipped
	## between frames, and those after the last whole frame, as junk or as
	## a frame cut short. Each is left out at 0.
	not_frames : U64, Model.MpegTail -> List((Str, Str))
	not_frames = |skipped, tail| {
		(key, after) = match tail {
			Clean => ("trailing", 0)
			Junk(n) => ("trailing", n)
			Cut(n) => ("truncated", n)
		}
		[("skipped", skipped), (key, after)].keep_if(|(_, n)| n > 0).map(|(k, n)| (k, JsonOut.num(n)))
	}

	## Streams end to end: what they share, their bit rate over all of
	## them, whether it varies, their total length, then each stream.
	joined_json : List(Model.MpegStream) -> Str
	joined_json = |streams| {
		headers = streams.map(|s| s.header)
		shared = |f| match headers.map(f) {
			[first, .. as rest] if rest.all(|x| x == first) => Known(first)
			_ => Missing
		}
		lengths = streams.map(|s| Audio.millis(Mpeg.duration(s)))
		total_ms = lengths.keep_oks(|l| match l {
			Known(n) => Ok(n)
			Missing => Err(NoLength)
		}).sum()
		total = if (lengths.all(|l| l != Missing)) Known(total_ms) else Missing
		bits = streams.map(Audio.stream_bytes).sum() * 8
		# Bits per millisecond are kbps.
		kbps = match total {
			Known(ms) if ms > 0 => Known((bits + ms // 2) // ms)
			_ => Missing
		}
		rates = streams.map(Mpeg.kbps)
		vbr = streams.any(Mpeg.vbr) or rates.any(|r| Ok(r) != rates.first())
		format = match shared(|h| h.layer) {
			Known(layer) => Known(Audio.format_name(layer))
			Missing => Missing
		}
		JsonOut.obj(
			Audio.known_str("format", format)
				.concat(Audio.known_num("sample_rate", shared(|h| h.sample_rate)))
				.concat(Audio.known_num("channels", shared(|h| Audio.channels(h.mode))))
				.concat(Audio.known_num("bitrate", kbps))
				.concat([("vbr", JsonOut.bool(vbr))])
				.concat(Audio.known_num("duration_ms", total))
				.concat([("streams", JsonOut.arr(streams.map(|s| JsonOut.obj(Audio.stream_pairs(s)))))]),
		)
	}

	mp4_codec_name : Model.Mp4Codec -> Str
	mp4_codec_name = |codec| match codec {
		Aac => "aac"
		Alac => "alac"
		Mp3 => "mp3"
		OtherCodec(kind) => kind.trim()
	}

	track_json : Model.Mp4Track -> Str
	track_json = |t| {
		kbps = match t.bytes {
			Known(n) => Model.Duration.kbps(t.duration, n)
			Missing => Missing
		}
		JsonOut.obj(
			[
				("format", JsonOut.str(Audio.mp4_codec_name(t.codec))),
				("sample_rate", JsonOut.num(t.sample_rate)),
				("channels", JsonOut.num(t.channels)),
			]
				.concat(Audio.known_num("bits", t.bits))
				.concat(Audio.known_num("bitrate", kbps))
				.concat([("duration_ms", JsonOut.num(Model.Duration.millis(t.duration)))])
				.concat(Audio.known_str("encoder", t.encoder))
				.concat([("how", JsonOut.str("moov"))]),
		)
	}

	flac_json : Model.FlacStream -> Str
	flac_json = |f| {
		length = match f.samples {
			Known(n) => Model.opt(Model.Duration.from(n, f.sample_rate))
			Missing => Missing
		}
		(kbps, ms) = match length {
			Known(d) => (Model.Duration.kbps(d, f.bytes), Known(Model.Duration.millis(d)))
			Missing => (Missing, Missing)
		}
		JsonOut.obj(
			[
				("format", JsonOut.str("flac")),
				("sample_rate", JsonOut.num(f.sample_rate)),
				("channels", JsonOut.num(f.channels)),
				("bits", JsonOut.num(f.bits)),
			]
				.concat(Audio.known_num("samples", f.samples))
				.concat(Audio.known_num("bitrate", kbps))
				.concat(Audio.known_num("duration_ms", ms))
				.concat(Audio.known_str("encoder", f.encoder))
				.concat([("how", JsonOut.str("streaminfo"))]),
		)
	}
}

## One part as the host sends it, with its reach byte.
packed : U64, List(U8), U8 -> List(U8)
packed = |audio, bytes, reach| {
	be = |n, shifts| shifts.map(|k| U64.shr_zf_wrap(n, k).to_u8_wrap())
	be(audio, [56, 48, 40, 32, 24, 16, 8, 0]).concat(be(bytes.len(), [24, 16, 8, 0])).append(reach).concat(bytes)
}

## A part holding the start of its audio.
part : U64, List(U8) -> List(U8)
part = |audio, bytes| packed(audio, bytes, 0)

## A part holding all of its audio, as --deep sends an MPEG stream.
whole : List(U8) -> List(U8)
whole = |bytes| packed(bytes.len(), bytes, Audio.whole_byte)

## A frame header: MPEG-1 layer III, 128 kbps, 44.1 kHz, joint stereo.
frames_128 : U64 -> List(U8)
frames_128 = |n| List.repeat([0xFF, 0xFB, 0x90, 0x40].concat(List.repeat(0, 413)), n).join()

be32_bytes : U64 -> List(U8)
be32_bytes = |n| [n // 16777216, (n // 65536) % 256, (n // 256) % 256, n % 256].map(|x| x.to_u8_wrap())

box : Str, List(U8) -> List(U8)
box = |kind, body| be32_bytes(body.len() + 8).concat(kind.to_utf8()).concat(body)

## A moov box with one track: an mdhd of `units` in `scale`, a sound hdlr,
## the sample entry given, and an stsz of three samples of 1000 bytes.
moov_track : U64, U64, List(U8) -> List(U8)
moov_track = |units, scale, entry| {
	mdhd = box("mdhd", List.repeat(0, 12).concat(be32_bytes(scale)).concat(be32_bytes(units)).concat([0, 0, 0, 0]))
	hdlr = box("hdlr", List.repeat(0, 8).concat("soun".to_utf8()).concat(List.repeat(0, 13)))
	stsd = box("stsd", [0, 0, 0, 0].concat(be32_bytes(1)).concat(entry))
	stsz = box("stsz", [0, 0, 0, 0].concat(be32_bytes(0)).concat(be32_bytes(3)).concat(List.repeat(be32_bytes(1000), 3).join()))
	stbl = box("stbl", stsd.concat(stsz))
	box("moov", box("mvhd", List.repeat(0, 100)).concat(box("trak", box("mdia", mdhd.concat(hdlr).concat(box("minf", stbl))))))
}

## An audio sample entry of 2 channels, 16 bits, 44.1 kHz, holding `inner`.
sample_entry : Str, List(U8) -> List(U8)
sample_entry = |kind, inner| box(kind, List.repeat(0, 7).concat([1]).concat(List.repeat(0, 8)).concat([0, 2, 0, 16, 0, 0, 0, 0, 0xAC, 0x44, 0, 0]).concat(inner))

# One MPEG part: a constant bit rate stream with no info frame.
expect {
	audio = frames_128(100)
	Audio.parse(part(audio.len(), audio)) == "{\"format\":\"mp3\",\"version\":\"MPEG-1 Layer III\",\"sample_rate\":44100,\"channels\":2,\"mode\":\"joint stereo\",\"bitrate\":128,\"vbr\":false,\"duration_ms\":2606,\"how\":\"estimate\"}"
}

# All of a stream with no info frame: its frames counted, and the bytes
# that are not frames.
expect {
	audio = frames_128(100)
	broken = frames_128(3).concat(List.repeat(0, 417)).concat(frames_128(3)).concat([0xFF, 0xFB, 0x90, 0x40, 0, 0])
	Audio.parse(whole(audio)) == "{\"format\":\"mp3\",\"version\":\"MPEG-1 Layer III\",\"sample_rate\":44100,\"channels\":2,\"mode\":\"joint stereo\",\"bitrate\":128,\"vbr\":false,\"frames\":100,\"duration_ms\":2612,\"how\":\"counted\"}"
		and Audio.parse(whole(broken)).ends_with("\"frames\":6,\"duration_ms\":157,\"how\":\"counted\",\"skipped\":417,\"truncated\":6}")
}

# Joined streams sent whole are each counted, and their lengths add up.
expect {
	json = Audio.parse(whole(frames_128(100)).concat(whole(frames_128(50))))
	json.contains("\"duration_ms\":3918,\"streams\":[")
		and json.contains("\"frames\":100,\"duration_ms\":2612,\"how\":\"counted\"}")
		and json.contains("\"frames\":50,\"duration_ms\":1306,\"how\":\"counted\"}]}")
}

## An Info frame counting 10 frames of 417 bytes, then 300 frames: audio
## well past the count.
past_count : List(U8)
past_count = {
	info = [0xFF, 0xFB, 0x90, 0x40].concat(List.repeat(0, 32)).concat("Info".to_utf8()).concat(be32_bytes(3)).concat(be32_bytes(10)).concat(be32_bytes(4170))
	info.concat(List.repeat(0, 417 - info.len())).concat(frames_128(300))
}

## What the info frame counts, the length that gives, and the bytes past
## it, in the JSON.
past_counts : Str
past_counts = "\"info_frame\":{\"frames\":10,\"bytes\":4170,\"duration_ms\":261,\"bytes_past\":121347}}"

# Audio past what its info frame counts, sent whole, is walked, and keeps
# what the info frame counts.
expect Audio.parse(whole(past_count)).ends_with("\"bitrate\":128,\"vbr\":false,\"frames\":300,\"duration_ms\":7837,\"how\":\"counted\",${past_counts}")

# Sent as its start, it is estimated, and keeps the same.
expect Audio.parse(part(past_count.len(), past_count.take_first(4096))).ends_with("\"bitrate\":128,\"vbr\":false,\"duration_ms\":7863,\"how\":\"estimate\",${past_counts}")

## The start of a WAV file whose "fmt " chunk, after a "JUNK" chunk of 3
## bytes and its pad byte, gives the format tag `format`, then its "data"
## chunk's header.
wave : U64 -> List(U8)
wave = |format| {
	le = |n, len| [0, 8, 16, 24].take_first(len).map(|k| U64.shr_zf_wrap(n, k).to_u8_wrap())
	junk = "JUNK".to_utf8().concat(le(3, 4)).concat([1, 2, 3, 0])
	fmt = "fmt ".to_utf8().concat(le(16, 4)).concat(le(format, 2)).concat(List.repeat(0, 14))
	"RIFF".to_utf8().concat(le(0, 4)).concat("WAVE".to_utf8()).concat(junk).concat(fmt).concat("data".to_utf8()).concat(le(0, 4))
}

# A WAV file of PCM sound gives no audio, though its sound holds MPEG frames.
expect Audio.parse(part(5000, wave(1).concat(frames_128(10)))) == ""

# An AIFF file gives no audio either.
expect Audio.parse(whole("FORM".to_utf8().concat([0, 0, 0, 0]).concat("AIFF".to_utf8()).concat(frames_128(10)))) == ""

# A WAV file of MPEG layer III audio is read as MPEG audio.
expect Audio.parse(part(5000, wave(0x55).concat(frames_128(10)))).contains("\"format\":\"mp3\"")

# Another RIFF form is no WAV file.
expect Audio.parse(part(5000, "RIFF".to_utf8().concat([0, 0, 0, 0]).concat("AVI ".to_utf8()).concat(frames_128(10)))) != ""

# Bytes holding no frame give no audio.
expect Audio.parse(part(100, List.repeat(0, 100))) == "" and Audio.parse([]) == ""

# Two MPEG parts are a joined file: the total length and each stream.
expect {
	one = frames_128(100)
	two = frames_128(50)
	json = Audio.parse(part(one.len(), one).concat(part(two.len(), two)))
	json.starts_with("{\"format\":\"mp3\",\"sample_rate\":44100,\"channels\":2,\"bitrate\":128,\"vbr\":false,\"duration_ms\":3909,\"streams\":[{\"format\":\"mp3\"")
		and json.contains("\"duration_ms\":1303,\"how\":\"estimate\"}]}")
}

# A part with no frame among joined parts is left out.
expect {
	audio = frames_128(10)
	Audio.read(part(5, [0, 0, 0, 0, 0]).concat(part(audio.len(), audio))).map_ok(|a| match a {
		Mpeg(_) => True
		_ => False
	}) == Ok(True)
}

# FLAC: STREAMINFO's numbers, the bit rate from the audio frames' size and
# the vendor string as the encoder.
expect {
	metadata = "fLaC".to_utf8().concat(Flac.sample_block(0, False, Flac.sample_streaminfo)).concat(Flac.sample_block(4, True, Flac.sample_comments([])))
	Audio.parse(part(2_500_000, metadata)) == "{\"format\":\"flac\",\"sample_rate\":44100,\"channels\":2,\"bits\":16,\"samples\":1000000,\"bitrate\":882,\"duration_ms\":22676,\"encoder\":\"vendor\",\"how\":\"streaminfo\"}"
}

# An m4a with AAC: the mdhd length, the sample entry's numbers and the bit
# rate from the sample sizes.
expect {
	esds = box("esds", [0, 0, 0, 0, 0x03, 0x19, 0, 1, 0, 0x04, 0x11, 0x40, 0x15])
	moov = moov_track(132300, 44100, sample_entry("mp4a", esds))
	Audio.parse(part(0, moov)) == "{\"format\":\"aac\",\"sample_rate\":44100,\"channels\":2,\"bitrate\":8,\"duration_ms\":3000,\"how\":\"moov\"}"
}

# An mp4a entry whose decoder config names MPEG-1 audio holds MP3.
expect {
	esds = box("esds", [0, 0, 0, 0, 0x03, 0x80, 0x80, 0x19, 0, 1, 0, 0x04, 0x11, 0x6B, 0x15])
	Audio.read(part(0, moov_track(100, 10, sample_entry("mp4a", esds)))).map_ok(|a| match a {
		Mp4Track(t) => t.codec == Mp3
		_ => False
	}) == Ok(True)
}

# ALAC: its config box gives the bits per sample, channels and sample rate.
expect {
	# Version and flags, frame length, compatible version, bit depth, three
	# tuning bytes, channels, max run, max frame bytes, average bit rate,
	# sample rate.
	config = box("alac", List.repeat(0, 4).concat(be32_bytes(4096)).concat([0, 24, 0, 0, 0, 2, 0, 0]).concat(List.repeat(0, 8)).concat(be32_bytes(96000)))
	moov = moov_track(192000, 96000, sample_entry("alac", config))
	Audio.parse(part(0, moov)) == "{\"format\":\"alac\",\"sample_rate\":96000,\"channels\":2,\"bits\":24,\"bitrate\":12,\"duration_ms\":2000,\"how\":\"moov\"}"
}

# A moov box with no sound track gives no audio.
expect Audio.parse(part(0, box("moov", box("mvhd", List.repeat(0, 100))))) == ""
