## Executable checks of the claims in .agents/roc-notes.md and
## .agents/roc-style.md that running code can check, one or a few
## expects per claim, each citing its note and heading or rule. Claims
## about what the compiler rejects or warns about are in check-notes.sh,
## which runs these too.

import NotesShared

NotesChecks :: [].{
	Inner :: U8.{
		make : U8 -> Inner
		make = |n| Inner.(n)
		get : Inner -> U8
		get = |Inner.(n)| n
	}

	Members := { idents : List(Str), ranked : Bool }.{
		count : Members -> U64
		count = |Members.({ idents, .. })| idents.len()
	}

	Span :: { length : U64, start : U64 }.{
		make : U64, U64 -> Span
		make = |start, length| Span.{ start, length }
		end : Span -> U64
		end = |Span.({ start, length })| start + length
	}
}

first_big : List(U64) -> Try(U64, [None])
first_big = |xs| {
	for x in xs {
		if x > 10 return Ok(x)
	}
	Err(None)
}

first_big_while : List(U64) -> U64
first_big_while = |xs| {
	var $i = 0
	while $i < xs.len() {
		x = xs.get($i) ?? 0
		if x > 10 return x
		$i = $i + 1
	}
	0
}

sum_before_three : List(U64) -> U64
sum_before_three = |xs| {
	var $sum = 0
	for x in xs {
		if x == 3 break
		$sum = $sum + x
	}
	$sum
}

found_in : List([X(U64), Y]) -> [Found(U64), NotFound]
found_in = |items| {
	for item in items {
		match item {
			X(v) if v > 1 => return Found(v)
			_ => {}
		}
	}
	NotFound
}

## A lambda's view of a var reassigned after the lambda is made, plus ten
## times the var's last value.
captured : {} -> U64
captured = |_| {
	var $n = 1
	read = |_| $n
	$n = 2
	read({}) + $n * 10
}

lambda_return : List(U64) -> List(U64)
lambda_return = |xs| xs.map(|x| {
	if x == 2 return 100
	x
})

whole_match : Try(U64, [E]) -> Str
whole_match = |t| match t {
	Ok(n) as result if n > 1 => if (result == Ok(n)) "named" else "not named"
	_ => "other"
}

peel : List(U8) -> Try({ value : U8, rest : List(U8) }, [NoByte, BadByte(U8)])
peel = |bytes| match bytes {
	[] => Err(NoByte)
	[255, ..] => Err(BadByte(255))
	[value, .. as rest] => Ok({ value, rest })
}

starts_with_byte : List(U8), U8 -> Bool
starts_with_byte = |bytes, expected| match bytes {
	[first, ..] if first == expected => True
	_ => False
}

both : Try(U64, [E]), Try(U64, [E]) -> U64
both = |a, b| match (a, b) {
	(Ok(x), Ok(y)) => x + y
	_ => 0
}

route : Str -> Str
route = |path| match path {
	"/users/${id}/${page}" => "${id}:${page}"
	"" | "profile" => "home"
	_ => "none"
}

parsed : Str, Str -> Try(U64, [InvalidFirst, InvalidSecond])
parsed = |a, b| {
	x = U64.from_str(a) ? |_| InvalidFirst
	y = U64.from_str(b) ? |_| InvalidSecond
	Ok(x + y)
}

checked_positive : U64 -> Try({}, [Zero])
checked_positive = |n| if (n > 0) Ok({}) else Err(Zero)

validated : U64 -> Try(U64, [Zero])
validated = |n| {
	_ = checked_positive(n)?
	Ok(n)
}

pair : U64 -> Try({ end : U64, had_escape : Bool }, [Bad])
pair = |n| if (n > 0) Ok({ end: n, had_escape: True }) else Err(Bad)

destructured : U64 -> Try(U64, [Bad])
destructured = |n| {
	{ end, had_escape } = pair(n)?
	if had_escape Ok(end) else Err(Bad)
}

only_end : U64 -> Try(U64, [Bad])
only_end = |n| {
	{ end, .. } = pair(n)?
	Ok(end)
}

step : { pos : U64, name : Str } -> { pos : U64, name : Str }
step = |state| { ..state, pos: state.pos + 1 }

name_of_rest : { items : List(U64), name : Str } -> Str
name_of_rest = |{ items, ..rest }| if (items.is_empty()) rest.name else ""

push_rest = |{ items, ..rest }, x| { ..rest, items: items.append(x) }

found : Try(U64, [Nope])
found = Ok(3)

missing : Try(U64, [Nope])
missing = Err(Nope)

# roc-notes.md, "Modules and types": aliases in a type module's block are
# used from other modules as Module.Name.
expect {
	s : NotesShared.Shape
	s = Circle(2)
	NotesShared.area(s) == 12
}

# roc-notes.md, "Modules and types": bare tags built in one module match in
# another, both ways.
expect NotesShared.area(Circle(1)) == 3
expect match NotesShared.built {
	Square(n) => n == 4
	Circle(_) => False
}

# roc-notes.md, "Checked values": outside its module an opaque type is
# built through its checked constructor and read through its accessors.
expect NotesShared.StarCount.from(9) == Err(OutOfRange)
expect NotesShared.StarCount.from(3).map_ok(|s| s.count()) == Ok(3)

# roc-notes.md, "Checked values": with is_eq, == works, also inside unions
# holding the type.
expect NotesShared.StarCount.from(3) == NotesShared.StarCount.from(3)
expect [Known(NotesShared.StarCount.from(2))] != [Known(NotesShared.StarCount.from(4))]

# roc-notes.md, "Checked values": opaque types nest inside a namespace block.
expect NotesChecks.Inner.make(7).get() == 7

# roc-notes.md, "Style": an order-keeping unique is a fold.
expect [3, 1, 3, 2, 1].fold([], |seen, x| if (seen.contains(x)) seen else seen.append(x)) == [3, 1, 2]

# roc-notes.md, "Naming": a lambda sees a var's value from when the lambda
# was made.
expect captured({}) == 21

# roc-notes.md, "Naming": `as` names a whole match.
expect whole_match(Ok(2)) == "named"

# roc-notes.md, "Control flow": return leaves the function from inside a
# for or a while, and a guard needs no else.
expect first_big([1, 20, 30]) == Ok(20)
expect first_big([1, 2]) == Err(None)
expect first_big_while([1, 20, 30]) == 20

# roc-notes.md, "Control flow": break exists.
expect sum_before_three([1, 2, 3, 4]) == 3

# roc-notes.md, "Control flow": a match arm can return.
expect found_in([Y, X(1), X(5), X(9)]) == Found(5)

# roc-notes.md, "Control flow": inside a lambda, return leaves only the
# lambda.
expect lambda_return([1, 2, 3]) == [1, 100, 3]

# roc-notes.md, "Control flow": a lookup is find_first.
expect [1, 5, 9].find_first(|x| x > 3) == Ok(5)

# roc-notes.md, "Control flow": ok_or unwraps.
expect found.ok_or(0) == 3
expect missing.ok_or(0) == 0

# roc-style.md, rule 7: |> is valid in 0.1.0.
expect ([1, 2] |> List.len) == 2

# roc-style.md, rule 12: `_ = x?` validates and discards.
expect validated(2) == Ok(2)
expect validated(0) == Err(Zero)

# roc-style.md, rule 13: destructure right out of ?.
expect destructured(5) == Ok(5)
expect destructured(0) == Err(Bad)

# roc-style.md, rule 14: ? with a lambda translates the error.
expect parsed("1", "2") == Ok(3)
expect parsed("x", "2") == Err(InvalidFirst)

# roc-style.md, rule 15: ?? gives a default.
expect ([1, 2].get(5) ?? 0) == 0

# roc-style.md, rule 19, and roc-notes.md, "Naming": list patterns peel
# bytes, `.. as rest` naming the tail.
expect peel([1, 2]) == Ok({ value: 1, rest: [2] })
expect peel([255]) == Err(BadByte(255))

# roc-style.md, rule 20: a guard tests the bound pieces of a list pattern.
expect starts_with_byte([7, 1], 7)
expect !starts_with_byte([1, 7], 7)

# roc-style.md, rule 21: a match over a tuple.
expect both(Ok(1), Ok(2)) == 3

# roc-style.md, rule 22: string patterns capture with interpolation, and
# `|` joins equal arms.
expect route("/users/7/2") == "7:2"
expect route("profile") == "home"

# roc-style.md, rule 25: a nominal record is built with `Name.{ ... }`.
expect NotesChecks.Members.{ idents: ["a", "b"], ranked: Bool.True }.count() == 2

# roc-style.md, rule 26: an opaque record is built by its own constructor.
expect NotesChecks.Span.make(2, 3).end() == 5

# roc-style.md, rule 29: from_le_bytes is in 0.1.0 and checks its bounds.
expect U32.from_le_bytes([0x78, 0x56, 0x34], 0) == Err(OutOfBounds)
expect U32.from_le_bytes([0x78, 0x56, 0x34, 0x12], 0) == Ok(0x12345678)
expect U16.from_le_bytes([0x34, 0x12], 0) == Ok(0x1234)
expect U64.from_le_bytes([1, 0, 0, 0, 0, 0, 0, 0], 0) == Ok(1)

# roc-style.md, rule 39: Bool.True and True are the same.
expect Bool.True == True

# roc-style.md, rule 40: a record update with `..`.
expect step({ pos: 1, name: "a" }) == { pos: 2, name: "a" }

# roc-style.md, rule 41: `..rest` in a parameter binds the other fields.
expect name_of_rest({ items: [], name: "a" }) == "a"

# roc-style.md, rule 41: an update from that rest can set the field again.
expect push_rest({ items: [1], n: 0 }, 2) == { items: [1, 2], n: 0 }

# roc-style.md, rule 42: `{ end, .. }` takes only what is needed.
expect only_end(4) == Ok(4)
