# Roc learnings (Roc 0.1.0, new compiler)

What we found writing the tag reader. Each point was checked by compiling
or running it.

## Modules and types

- A type module exposes one type: `Model :: [].{ ... }`. Aliases declared
  inside its block are public and used from other modules as `Model.Tag`.
  That is how one file holds a family of shared types.
- Use plain aliases (`:`) for unions shared across modules. Bare tags do
  fit a nominal union (`:=`) from another module, when built or matched
  where the nominal type is expected, but a value already typed as a
  plain union never becomes the nominal type ("A plain tag union is never
  the same as a nominal type"), so mixing the two breaks at the seams.
- Bare tags match across modules: a module can build `Known(x)` or
  `Id3v2({ major, revision })` and another can match on them.
- Import cycles are rejected. Shared code goes in modules every parser
  imports (`Model.roc`, `Bytes.roc`), never in a parser others import.
- Everything inside a type's block is public; top-level definitions outside
  it are private to the file.
- A name defined in the block shadows a builtin type with a warning
  (`Encoding` did); pick another name.

## Checked values

- No range or refinement types: fixed widths only (U8, U64...). For a
  bounded value, use an opaque type (`::`) with a constructor that checks:

      StarCount :: U8.{
          from : U8 -> Try(StarCount, [OutOfRange])
          from = |n| if (n <= 5) Ok(StarCount.(n)) else Err(OutOfRange)
          count : StarCount -> U8
          count = |StarCount.(n)| n
          is_eq : StarCount, StarCount -> Bool
          is_eq = |StarCount.(a), StarCount.(b)| a == b
      }

  Outside the module it can only be built through `from`, and read through
  its accessors. `==` needs the `is_eq` opt-in, also inside unions holding it.
- Nested opaque types work inside a namespace block (`Model.StarCount`).

## Style

- Use the strictest idiom that does the job (kch): "anything can happen
  inside a for loop or if/else nest, but a map is only a map, a fold is only
  a fold, a switch is only a switch". So: `map` for one-to-one, `keep_if`
  to filter, `find_first` to look up, `fold` / `fold_try` / `fold_until` to
  accumulate, `match` (over tuples too) to pick between cases, and a loop or
  `else if` chain only when nothing narrower fits.
- `roc-style.md`, next to this file, describes how Roc's author writes Roc;
  where it differs from this file, this file wins. A loop where a list
  function fits needs a measured speed reason.
- Whole-list transforms are pipelines of `keep_if`, `map`, `join_map`,
  `keep_oks`, `fold` and `find_first`, not `var` plus loops. An
  order-keeping unique is a fold:
  `.fold([], |seen, x| if (seen.contains(x)) seen else seen.append(x))`.
- Byte scanning with a cursor is a `while` over `var $index`; leaving a
  list early is `for` plus `return`, or `fold_try` / `fold_until`, never a
  flag carried through a fold. Guards return; never nest `else {}`.

## Naming (langref naming.md, 0.1.0)

- `_name` marks an unused name; using it after all is a warning. A bare `_`
  names nothing.
- A lambda can read a `var` but not reassign it, and sees its value from
  when the lambda was made. Roc 0.2.0 forbids closures capturing a `var` at
  all: pass the value in or fold instead.
- Tag and type names: no underscores, by convention (the compiler accepts
  them without a warning). Type variables may be descriptive
  (`elem`, `state`); `_elem` or `_` for one that needn't match another.
- Top-level constants are computed at compile time, so lookup tables cost
  nothing at run time.
- `as` names a whole match too: `Ok(n) as result`, `[first, .. as rest]`.

## Control flow

- `return` exits the function, also from inside a `for` or `while` body in
  a pure function. A guard needs no else: `if joined != "" return Known(joined)`.
- `break` exists; `continue` does not. Filter the loop's input instead:
  `for f in frames.keep_if(|f| ids.contains(f.id)) { ... }`.
- A match arm can return: `match f { X(v) if cond => return Found(v), _ => {} }`.
- Inside a lambda (`map`, `fold` callbacks) `return` leaves only the lambda:
  `xs.map(|x| {` / `if x == 2 return 100` / `x })` (one statement per
  line; `;` is a syntax error) gives `[1, 100, 3]`. Use a `for`
  loop to leave the function.
- Braces in a branch are needed only for several statements or a `$var`
  reassignment.
- Prefer guards and early returns to `var $found` plus nested
  `if ... { } else {}`. A lookup is `find_first`; a `for` with `return` is
  for leaving early when the step needs more than one expression:

      match frames.find_first(|f| ok(f)) {
          Ok(f) => Known(f)
          Err(_) => Missing
      }
- `try.ok_or(x)` unwraps (Ok(v) gives v, not Known(v)); match when the result
  must be wrapped.

## Tests

- `expect` blocks at the end of a module; `roc test Module.roc` runs them,
  and a module's tests also run when a module importing it is tested.
- A helper defined inside an `expect` block is easy to mistake for a module
  member when editing by script: scope edits to the type's block.

## Building with Go (cgo)

- `roc build app.roc --output=lib/<target>/libapp.a` gives an archive Go
  links with `#cgo LDFLAGS`. Go's build cache doesn't see the archive
  change, so the build writes a generated Go file holding the archive's hash
  to force a relink.
- `roc glue` regenerates the C header; rerun it whenever the platform's
  provided functions change.
- A Roc crash ends the process: parsers bounds-check every read and never
  recurse deeply.
- Unsigned underflow and any overflow crash (`a - b` with `b > a` on U64,
  `255 + 1` on U8). Parsers subtract with `Bytes.sat_sub` and say which
  invariant rules out overflow where they add.
- `roc check` exits 2 on warnings alone (1 on errors), so `build.sh`, under
  `set -e`, treats a warning as a failure.
- Don't read a result from its last line: `roc check ... | tail -1` shows
  a blank line, and `roc test` ends with "Compilation failed with N error."
  on a compile error, while its summary can say "0 compiler errors" for a
  type error and still exit 1. Check the exit code, or grep for passed,
  failed, error.

## Checks

`checks/` checks the claims here and in `roc-style.md` that running code
can: `NotesChecks.roc` those a program shows, `check-notes.sh` those
about the compiler's errors and warnings. `build.sh` runs them; a new
claim gets its check there. Not checked:

- Here: that there are no range or refinement types (an absence); what
  Roc 0.2.0 forbids; under "Building with Go", the archive, Go's build
  cache, `roc glue` and a crash ending the process, which the build and
  the Go tests rely on but nothing checks alone, and the last lines `roc
  check` and `roc test` print; the editing advice under "Tests".
- `roc-style.md`: the counts and citations from Richard Feldman's code,
  which describe his code, not the language.
- `roc-go-interop.md`: all of it, measured on a spike outside this
  repository, hosted functions having to be effectful included.
