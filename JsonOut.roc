## Building JSON text. The Go host decodes what these produce, so every
## string goes through `str`, which escapes it.
JsonOut :: [].{

	## A quoted, escaped JSON string.
	str : Str -> Str
	str = |s| {
		var $out = List.with_capacity(s.count_utf8_bytes() + 2)
		$out = $out.append(0x22)
		for b in s.to_utf8() {
			if b == 0x22 {
				$out = $out.append(0x5C).append(0x22)
			} else if b == 0x5C {
				$out = $out.append(0x5C).append(0x5C)
			} else if b == 0x0A {
				$out = $out.append(0x5C).append(0x6E)
			} else if b == 0x0D {
				$out = $out.append(0x5C).append(0x72)
			} else if b == 0x09 {
				$out = $out.append(0x5C).append(0x74)
			} else if b < 0x20 or b == 0x7F {
				$out = $out.concat("\\u00".to_utf8()).concat(JsonOut.hex_byte(b).to_utf8())
			} else {
				$out = $out.append(b)
			}
		}
		$out = $out.append(0x22)
		Str.from_utf8_lossy($out)
	}

	num : U64 -> Str
	num = |n| n.to_str()

	bool : Bool -> Str
	bool = |b| if (b) "true" else "false"

	## A JSON array of already-encoded values.
	arr : List(Str) -> Str
	arr = |items| "[${Str.join_with(items, ",")}]"

	## A JSON array of strings.
	strs : List(Str) -> Str
	strs = |items| JsonOut.arr(items.map(JsonOut.str))

	## A JSON object from keys and already-encoded values, in order.
	obj : List((Str, Str)) -> Str
	obj = |pairs| {
		fields = pairs.map(|(k, v)| "${JsonOut.str(k)}:${v}")
		"{${Str.join_with(fields, ",")}}"
	}

	## Two lowercase hex digits.
	hex_byte : U8 -> Str
	hex_byte = |b| {
		digits = "0123456789abcdef".to_utf8()
		hi = digits.get(U8.shr_zf_wrap(b, 4).to_u64()) ?? 0x30
		lo = digits.get(U8.bitwise_and(b, 0x0F).to_u64()) ?? 0x30
		Str.from_utf8_lossy([hi, lo])
	}
}

expect JsonOut.str("a\"b\\c") == "\"a\\\"b\\\\c\""
expect JsonOut.str("tab\there\n") == "\"tab\\there\\n\""
expect JsonOut.str("\u(01)") == "\"\\u0001\""
expect JsonOut.str("caf\u(e9)") == "\"caf\u(e9)\""
expect JsonOut.obj([("a", "1"), ("b", JsonOut.str("x"))]) == "{\"a\":1,\"b\":\"x\"}"
expect JsonOut.strs(["x", "y"]) == "[\"x\",\"y\"]"
expect JsonOut.hex_byte(0xAF) == "af"
