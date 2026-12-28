#!/bin/sh
# Checks the claims in .agents/roc-notes.md and .agents/roc-style.md that
# running code can check. NotesChecks.roc holds those a running program
# shows; the snippets below hold those about what the compiler rejects or
# warns about, each compiled on its own and checked by the exit status
# (1 for an error, 2 for warnings alone) and a phrase of the message.
# build.sh runs this; it prints one line per claim that fails.
set -e
here=$(cd "$(dirname "$0")" && pwd)
roc test "$here/NotesChecks.roc"

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
failed=0
checked=0

# claim NOTE STATUS PHRASE CMD FILE: running `roc CMD FILE` in the snippet
# directory exits with STATUS and prints PHRASE. The snippet's files are
# written before the call.
claim() {
	checked=$((checked + 1))
	status=0
	(cd "$dir" && roc "$4" "$5") >"$dir/out" 2>&1 || status=$?
	if [ "$status" != "$2" ] || ! grep -q "$3" "$dir/out"; then
		echo "check-notes: $1: exit $status, expected $2 and \"$3\"" >&2
		failed=$((failed + 1))
	fi
	rm -f "$dir"/*.roc
}

# A one-module snippet whose block is read from stdin.
snippet() {
	{ echo "Snip :: [].{"; cat; echo "}"; } >"$dir/Snip.roc"
}

# roc-notes.md, "Modules and types": a nominal union does not take a plain
# union's value built in another module.
cat >"$dir/A.roc" <<'EOF'
A :: [].{
	Color := [Red, Blue]
	name : Color -> Str
	name = |c| match c {
		Red => "red"
		Blue => "blue"
	}
}
EOF
cat >"$dir/B.roc" <<'EOF'
import A
B :: [].{
	plain : [Red, Blue]
	plain = Red
	x : Str
	x = A.name(B.plain)
}
EOF
claim "roc-notes.md, Modules and types: nominal union and plain tags" 1 "never the same as a nominal type" check B.roc

# roc-notes.md, "Modules and types": import cycles are rejected.
printf 'import D\nC :: [].{\n\tx : U64\n\tx = D.y\n}\n' >"$dir/C.roc"
printf 'import C\nD :: [].{\n\ty : U64\n\ty = 1\n\tz : U64\n\tz = C.x\n}\n' >"$dir/D.roc"
claim "roc-notes.md, Modules and types: import cycles" 1 "import cycle detected" check C.roc

# roc-notes.md, "Modules and types": top-level definitions outside the
# block are private to the file.
printf 'A :: [].{}\n\nhelper : U64 -> U64\nhelper = |n| n + 1\n' >"$dir/A.roc"
printf 'import A\nB :: [].{\n\tx : U64\n\tx = A.helper(1)\n}\n' >"$dir/B.roc"
claim "roc-notes.md, Modules and types: top level is private" 1 "does not exist" check B.roc

# roc-notes.md, "Modules and types": a name in the block shadows a builtin
# type with a warning.
snippet <<'EOF'
	Encoding : [A, B]
	pick : Encoding -> U8
	pick = |e| match e {
		A => 1
		B => 2
	}
EOF
claim "roc-notes.md, Modules and types: shadowing a builtin type" 2 "builtin type shadowed" check Snip.roc

# roc-notes.md, "Checked values": outside its module an opaque type can't
# be built but through its constructor.
printf 'A :: [].{\n\tCount :: U8.{\n\t\tmake : U8 -> Count\n\t\tmake = |n| Count.(n)\n\t}\n}\n' >"$dir/A.roc"
printf 'import A\nB :: [].{\n\tx : A.Count\n\tx = A.Count.(3)\n}\n' >"$dir/B.roc"
claim "roc-notes.md, Checked values: opaque outside its module" 1 "cannot use opaque nominal type" check B.roc

# roc-notes.md, "Checked values": == needs the is_eq opt-in, also inside
# unions holding the type.
snippet <<'EOF'
	Count :: U8.{
		make : U8 -> Count
		make = |n| Count.(n)
	}
	same : U8 -> Bool
	same = |n| Snip.Count.make(n) == Snip.Count.make(n)
EOF
claim "roc-notes.md, Checked values: == without is_eq" 1 "missing method" check Snip.roc
snippet <<'EOF'
	Count :: U8.{
		make : U8 -> Count
		make = |n| Count.(n)
	}
	same : U8 -> Bool
	same = |n| [Known(Snip.Count.make(n))] == [Known(Snip.Count.make(n))]
EOF
claim "roc-notes.md, Checked values: == in a union without is_eq" 1 "does not support equality" check Snip.roc

# roc-notes.md, "Naming": using an _name is a warning.
snippet <<'EOF'
	f : U64 -> U64
	f = |_n| _n + 1
EOF
claim "roc-notes.md, Naming: using _name" 2 "underscore variable used" check Snip.roc

# roc-notes.md, "Naming": a lambda can't reassign a var.
snippet <<'EOF'
	f : U64 -> U64
	f = |n| {
		var $x = n
		bump = |_| { $x = $x + 1 }
		bump({})
		$x
	}
EOF
claim "roc-notes.md, Naming: a lambda reassigning a var" 1 "var reassignment error" check Snip.roc

# roc-notes.md, "Naming": top-level constants are computed at compile
# time, so a crash in one is a compile error.
snippet <<'EOF'
	x : U64
	x = if (1 + 1 == 2) crash "Snip: evaluated" else 0
EOF
claim "roc-notes.md, Naming: top-level constants at compile time" 1 "Snip: evaluated" check Snip.roc

# roc-notes.md, "Control flow", and roc-style.md, rule 9: there is no
# continue.
snippet <<'EOF'
	f : List(U64) -> U64
	f = |xs| {
		var $s = 0
		for x in xs {
			if x == 2 continue
			$s = $s + x
		}
		$s
	}
EOF
claim "roc-notes.md, Control flow: no continue" 1 "name not in scope" check Snip.roc

# roc-notes.md, "Control flow": a $var reassignment in a branch needs
# braces.
snippet <<'EOF'
	f : U64 -> U64
	f = |n| {
		var $x = 0
		if n > 1 $x = 5
		$x
	}
EOF
claim "roc-notes.md, Control flow: a bare \$var reassignment" 1 "unexpected expression syntax" check Snip.roc

# roc-notes.md, "Tests": testing a module runs the tests of the modules it
# imports.
printf 'A :: [].{}\n\nexpect 1 == 1\n' >"$dir/A.roc"
printf 'import A\nB :: [].{}\n\nexpect 2 == 2\n' >"$dir/B.roc"
claim "roc-notes.md, Tests: imported modules' tests run" 0 "All (2) tests passed" test B.roc

# roc-notes.md, "Building with Go": unsigned underflow and any overflow
# crash.
snippet <<'EOF'
	one : U64
	one = 1
	under : U64
	under = Snip.one - 2
EOF
claim "roc-notes.md, Building with Go: U64 underflow" 1 "Integer subtraction overflowed" check Snip.roc
snippet <<'EOF'
	top : U8
	top = 255
	over : U8
	over = Snip.top + 1
EOF
claim "roc-notes.md, Building with Go: U8 overflow" 1 "Integer addition overflowed" check Snip.roc

# roc-notes.md, "Building with Go", and roc-style.md, rule 33: shadowing
# is a warning, and roc check exits 2 on warnings alone.
snippet <<'EOF'
	f : U64 -> U64
	f = |n| {
		g = |n| n + 1
		g(n)
	}
EOF
claim "roc-notes.md, Building with Go: shadowing exits 2" 2 "duplicate definition" check Snip.roc

# roc-notes.md, "Building with Go": roc test exits nonzero on a compile
# error even when every expect passes.
snippet <<'EOF'
	x : U64
	x = "text"
EOF
echo 'expect 1 == 1' >>"$dir/Snip.roc"
claim "roc-notes.md, Building with Go: roc test and compile errors" 1 "Compilation failed with 1 error" test Snip.roc

# roc-style.md, rule 9: the var update call `$x->f(y)` is not in 0.1.0.
snippet <<'EOF'
	f : U64 -> List(U64)
	f = |n| {
		var $xs = []
		$xs->append(n)
		$xs
	}
EOF
claim "roc-style.md, rule 9: no \$x->f(y)" 1 "name not in scope" check Snip.roc

# roc-style.md, rule 29: there is no big-endian from_be_bytes.
snippet <<'EOF'
	f : List(U8) -> Try(U32, [OutOfBounds])
	f = |b| U32.from_be_bytes(b, 0)
EOF
claim "roc-style.md, rule 29: no from_be_bytes" 1 "does not exist" check Snip.roc

# roc-style.md, rule 38: roc fmt puts parens around a one-line if's
# condition.
snippet <<'EOF'
	f : U64 -> U64
	f = |n| if n > 1 2 else 3
EOF
checked=$((checked + 1))
if ! roc fmt --stdin <"$dir/Snip.roc" 2>&1 | grep -q 'if (n > 1) 2 else 3'; then
	echo "check-notes: roc-style.md, rule 38: roc fmt leaves a one-line if bare" >&2
	failed=$((failed + 1))
fi

if [ "$failed" -gt 0 ]; then
	echo "check-notes: $failed of $checked compiler claims fail" >&2
	exit 1
fi
echo "check-notes: all $checked compiler claims hold"
