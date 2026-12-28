## Building JSON text. The Go host decodes what these produce, so every
## string goes through `str`, which escapes it.
import Bytes

JsonOut :: [].{

	## A quoted, escaped JSON string.
	str : Str -> Str
	str = |s| {
		body = s.to_utf8().fold(List.with_capacity(s.count_utf8_bytes() + 2).append(0x22), JsonOut.append_escaped)
		Str.from_utf8_lossy(body.append(0x22))
	}

	## `out` with one byte of a JSON string appended, escaped when it must be.
	append_escaped : List(U8), U8 -> List(U8)
	append_escaped = |out, b| match b {
		0x22 => out.append(0x5C).append(0x22)
		0x5C => out.append(0x5C).append(0x5C)
		0x0A => out.append(0x5C).append(0x6E)
		0x0D => out.append(0x5C).append(0x72)
		0x09 => out.append(0x5C).append(0x74)
		_ if b < 0x20 or b == 0x7F => out.concat("\\u00".to_utf8()).concat(Bytes.hex_byte(b).to_utf8())
		_ => out.append(b)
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
}

expect JsonOut.str("a\"b\\c") == "\"a\\\"b\\\\c\""
expect JsonOut.str("tab\there\n") == "\"tab\\there\\n\""
expect JsonOut.str("\u(01)") == "\"\\u0001\""
expect JsonOut.str("caf\u(e9)") == "\"caf\u(e9)\""
expect JsonOut.obj([("a", "1"), ("b", JsonOut.str("x"))]) == "{\"a\":1,\"b\":\"x\"}"
expect JsonOut.strs(["x", "y"]) == "[\"x\",\"y\"]"
expect Bytes.hex_byte(0xAF) == "af"
