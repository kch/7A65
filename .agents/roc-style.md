# Roc style, from Richard Feldman's own code

How Roc's author writes Roc, as a reference for the language's idioms. Where
it differs from `roc-notes.md`, the notes win. Style is the project's taste,
which takes the strictest form that fits (list functions such as `map`,
`keep_if`, `fold` and `find_first` over `var` plus `for`), unless a measured
difference in speed says otherwise. Plain aliases (`:`) for unions shared
across modules are not taste: a `:=` union doesn't match bare tags built in
another module, and the parsers rely on that.

Source: his commits to github.com/roc-lang/roc since 2025-01-01 (3,640 touching `.roc`; 1,804 add lines), new syntax only. Counts are over 5,648 functions he added Sep to Dec 2026; quotes come from the glue generators (`src/glue`), `Builtin.roc`, his parser tests, and the langref, which he wrote most of. Our toolchain is 0.1.0 (2026-11-23).
Citations are `sha:path:line` in that commit. "Thin" marks rules resting on a handful of uses. Real code is tab-indented; examples here use two spaces.

## Loops or list functions

Of 655 recent functions that walk a list, 370 use only `for`/`while`, 249 only list functions, 36 both. In the glue code, his cleanest application code, it is 16 loops to 4 list functions.

1. Accumulating a result (filter plus map, building a list or string, several values): `var` plus `for`, then return the var.
   ```roc
   var $names = []
   for field in fields {
     if !field.is_padding {
       $names = $names.append(field.name)
     }
   }
   $names
   ```
   8b23eefec2:src/glue/src/RustGlue.roc:64-72
2. One step (a projection, predicate, count, sum): a list function inline, nested rather than chained.
   `List.map(tu.tags, |tag| tag.name)` 79e5fe3ad9:src/glue/src/RustGlue.roc:103
   `rank = List.count_if($ranked, |settled| settled.plain == member.ident)` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:192
   `total = List.sum(List.map(catalog({}), |shape| shape.sides))` fb07afb5b8:test/cli/pack_comptime/Shapes.roc:34
3. Mix them: let a list function prepare the input, then walk it with `for`.
   `for member in List.sort_with($members, |left, right| compare_bytes(left.ident_bytes, right.ident_bytes)) {` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:171
4. Order-keeping dedupe is a `for` with a `contains` guard:
   ```roc
   if !previous_renamed and !List.contains($colliding, $previous.roc_name) {
     $colliding = $colliding.append($previous.roc_name)
   ```
   79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:317-318
5. Byte cursors: `while $index < len` with an explicit index, `break` when done. 416 such loops since June 2026.
   ```roc
   while $index < len {
     if is_json_scalar_delimiter(str_get_utf8_byte_unsafe(s, $index)) {
       break
     } else {
       $index = $index + 1
   ```
   4603867a77:src/build/roc/Builtin.roc:28469-28473
6. Need a position next to the item? He keeps a counter var. The glue code never uses `with_index`.
   `var $position = 0` ... `$position = $position + 1` 1422518acf:src/glue/src/RustGlue.roc:609-616
7. Method chains are rare: 148 continuation lines starting with `.` in about 127k lines he added since June 2026. `|>` is valid in 0.1.0 but appears in 48 lines, none in glue. Name an intermediate instead.
8. `fold_until`/`fold_try`: about 6 uses in two years. Thin. When he does use one:
   `index = input.fold_until(0, |i, elem| if check(elem) Continue(i + 1) else Break(i))` 9e9289aeaf:test/fx/check_then_test_served_callees_pkg/P.roc:38
9. `break` is in 0.1.0; `continue` is not (360a40de44:docs/langref/statements.md:574, langref). `$x->append(y)` (var update call) arrived after 0.1.0 (d0bf816fc8), so not for us.

## Early exit and errors

10. Guard, `return Err(...)`, flat happy path, one `?` per step:
    ```roc
    head = take_token(state)?
    if !Str.is_eq(head.value, marker) {
      return Err(Bad)
    }
    count = take_token(head.rest)?
    ```
    e1ffd1ef8d:test/cli/ParserCountedFormat.roc:126-132
11. A search or a check returns from inside the `for`:
    ```roc
    for symbol in symbols {
      if fixed.contains(symbol) {
        return Err(symbol_error(symbol))
      }
    }
    Ok({})
    ```
    1422518acf:src/glue/platform/TypeNamePlan.roc:103-109
12. A check whose `Ok` is `{}` stands alone with `?`: `undeclarable_symbol_rust(symbols)?` 1422518acf:src/glue/src/RustGlue.roc:30.
    Validate and discard: `_ = Json.skip_json_value(encoding, JsonState.Input(trimmed))?` 7be76061a7:src/build/roc/Builtin.roc:359
13. Destructure right out of `?`: `{ end, had_escape } = find_json_string_end(tail, 0)?` 4603867a77:src/build/roc/Builtin.roc:28227
14. Translate errors at the boundary: `.map_err(|HostErr(e)| ReadErr(e))` 0ec30c9064:test/fx/platform/Proc.roc:104,
    or `x = U64.from_str(a) ? |_| InvalidFirst` aa117847ff:docs/langref/errors.md:139.
15. `??` appears only in tests (`Dict.get(...) ?? 0`, fb07afb5b8:test/cli/pack_comptime/PackComptime.roc:17), never in glue or Builtin.
    There he matches both arms (c59b3f1487:test/http-headers/app.roc:16-19) or names the default in a helper whose doc says it:
    `## The byte at \`index\`, or 0 past the end of \`s\`.` 4603867a77:src/build/roc/Builtin.roc:28480
16. One closed error union per format, payloads carry the detail, and a comment says why:
    `# Each operation owns the complete format error, even when its implementation produces only one branch of it.`
    `ParseError : [BadByte(U8), NoByte, Separator(Str), Start(U64)]` a192c58059:test/cli/ParserFormatErrorComposition.roc:5-7
17. Error text states expected versus found: `InvalidJson("Expected a list of ${...}, but found a list of ${...}")` 7be76061a7:src/build/roc/Builtin.roc:434
18. `crash` only on a broken invariant, prefixed with the component; even an "impossible" `Err` gets an arm.
    ```roc
    Err(_) => {
      crash "glue invariant violated: a declaration has no member ${U64.to_str(index)}"
    ```
    79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:145-146

## Pattern matching

19. List patterns peel bytes; `.. as rest` names the tail; no indexing.
    ```roc
    parse_u8 = |_, state| match state.bytes {
      [] => Err(NoByte)
      [255, ..] => Err(BadByte(255))
      [value, .. as bytes] => Ok({ value, rest: State.{ bytes } })
    ```
    b275a7b2f4:test/cli/ParserFormatErrorComposition.roc:7-10
20. Guards test the bound pieces; a `_` arm follows.
    `[first, .. as rest] if first == expected => Ok({ value: first, rest })` 9e9289aeaf:test/fx/check_then_test_served_callees_pkg/P.roc:46
    `Ok({ before, after }) if !before.is_empty() =>` 4b41d0d83a:test/http-headers/platform/Headers.roc:58
21. Two values at once: match a tuple, not nested matches (82 `match (` lines since June 2026).
    `match (decoded.route_method, decoded.route_path) {` / `(Ok(method), Ok(path)) => route_score(method, path)` / `_ => 0`
    3fee4c7c55:test/http-headers/app.roc:75-77
22. String patterns capture with interpolation; `|` joins equal arms.
    `("GET", "/users/${id}/${page}") =>` ... `"" | "profile" => 1000 + Str.count_utf8_bytes(id)` 3fee4c7c55:test/http-headers/app.roc:104-106
23. Match the call directly when it returns a state tag:
    ```roc
    match type_table.single_variant_payload(type_id, tu) {
      SinglePayloadStruct(_) => [struct_name, "${struct_name}Release"]
      NotSingleVariant => type_names_declared_as_union_rust(type_table, type_id, tu, struct_name)
    ```
    33bc3686f6:src/glue/src/RustGlue.roc:703-705
24. `as` on a whole pattern: no uses found. He only writes `.. as rest`. Thin.

## Types

25. `:=` (nominal) is his default for named records and unions with methods (in his tests: about 1,550 declarations, against 500 `::` and 360 `:`).
    `MemberIdents := { idents : List(Str), ranked : Bool }.{` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:138
    Built with `MemberIdents.{ idents: $settled, ranked: Bool.True }` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:204
26. `::` (opaque) when outsiders must use constructors: `Span :: { length : U64, start : U64 }.{` / `make = |start, length| Span.{ start, length }` 50bd51388a:test/cli/BoxyNominalBoxField.roc:7-9.
    `Name :: [].{}` makes a namespace-only module: `ParserCountedFormat :: [].{}` e1ffd1ef8d:test/cli/ParserCountedFormat.roc:1
27. `:` (alias) for private plumbing shapes: `Claim : { name : Str, bytes : List(U8), roc_name : Str, id : U64, reserved : Bool }` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:283
28. Related types nest in the owner's block: `Declared := { roc_name : Str, id : U64, names : List(Str) }` sits inside `TypeNamePlan := ... .{` 1422518acf:src/glue/platform/TypeNamePlan.roc:45
29. Checked reads return `Try` with one named failure, documented by `expect` examples:
    `## expect U32.from_le_bytes([0x78, 0x56, 0x34], 0) == Err(OutOfBounds)` / `from_le_bytes : List(U8), U64 -> Try(U32, [OutOfBounds, ..])` badd09c0b5:src/build/roc/Builtin.roc:9328-9330.
    `U16`/`U32`/`U64.from_le_bytes` are in 0.1.0; there is no big-endian version.
30. More than two outcomes are tags, not ints or flag pairs: `compare_bytes : List(U8), List(U8) -> [Before, Same, After]` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:230
    `json_value_kind : ... -> Try([String, Number(Str), Boolean, Null, List, Object], [InvalidJson(Str)])` 7be76061a7:src/build/roc/Builtin.roc:356

## Naming, size, docs, layout

31. Annotate every definition (RustGlue at HEAD: 98 of 101). Put `##` on most, written as a noun phrase for what comes back:
    `## The index of the first byte at or after \`start\` that is not JSON whitespace, or the length of \`s\` when there is none.` 4603867a77:src/build/roc/Builtin.roc:28444-28445
32. `#` comments give the invariant that makes the next lines correct:
    `# Sorted by identifier, the members that share one are neighbors.` 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:166
    `# the dropped prefix is ASCII whitespace, so the cut is a UTF-8 boundary` 4603867a77:src/build/roc/Builtin.roc:28438
33. Shadowing warns, so each step gets its own name: `after_key = Str.trim_start(key_parts.after)` ... `after_colon = Str.trim_start(Str.drop_prefix(after_key, ":"))` 58cdf518c9:test/json-decoder/platform/Json.roc:148-154
34. Domain affixes over namespaces: every RustGlue helper ends in `_rust`, Builtin's JSON helpers start with `json_`; predicates are `is_*`. Lambda params are words (`|settled|`, `|left, right|`): 38 of 42 in glue.
35. Small functions: median 1 to 4 lines since June 2026, 90th percentile 12 to 27. A scanner with real state stays whole (`disambiguated_from` is about 50 lines, 79e5fe3ad9:src/glue/platform/TypeNamePlan.roc:286).
36. Context goes in as explicit parameters, even six: `rust_record_fields_decl = |type_table, duplicate_names, preferred_names, field_idents, fields, width| {` 79e5fe3ad9:src/glue/src/RustGlue.roc:118
37. Private helpers go top level, outside the `.{ }` block: "putting private helper functions at the top level, which is where they go in Elm too" e6e36e982e:docs/langref/modules.md:187. Builtin's `json_*` helpers follow this; the glue platform keeps some inside, so it is not strict.
38. One-line `if` gets parens around the condition (from `roc fmt`); block `if` does not: `Ok({ after, body: if (had_escape) HasEscapes(raw) else NoEscapes(raw) })` 4603867a77:src/build/roc/Builtin.roc:28234
39. Methods outnumber qualified calls about 2 to 1 in tests, but glue calls list functions qualified (`List.map(xs, f)`, `List.any(...)`). `Bool.True` (glue) and `True` (Builtin) both appear, about evenly.

## Records

40. Update a cursor with `..`: `rest: { ..state, pos: state.pos + 1 }` b88c2c4e5e:test/cli/Issue13052ListFieldNames.roc:38. Common in tests (459 lines); glue and Builtin build records whole.
41. Destructure in parameters, rest and nominals included: `|{ items, ..rest }, x|`
    binds the rest of a record, but in 0.1.0 `{ ..rest, items: ... }` can't add the
    field back ("You cannot add new fields to a record with the record update
    syntax"); update the whole record instead (`{ ..r, items: r.items.append(x) }`).
    a9d2a735e1:test/cli/boxy_open_row_rest/Main.roc:21 is from a newer compiler.
    `names = |Node.({ name, kids })|` 420aeec302:test/cli/DerivedCodecRepeatedNominals.roc:25
42. Take only what you need with `..`: `{ end, .. } = find_json_string_end(s, start)?` 4603867a77:src/build/roc/Builtin.roc:28285
43. Pun fields whose names match: `Ok({ value, rest: State.{ bytes } })` b275a7b2f4:test/cli/ParserFormatErrorComposition.roc:10

## Parsers and tests

44. A parse step is `State -> Try({ value : a, rest : State }, Err)`, with the remaining input wrapped in a nominal: `State := { bytes : List(U8) }` b275a7b2f4:test/cli/ParserFormatErrorComposition.roc:3
45. Tests are top-level `expect`s next to the code; a `##` line above each says what it guards:
    `## A counted record stops at its declared count, so trailing input is left for the caller rather than being read as another field.` e1ffd1ef8d:test/cli/ParserCountedFormat.roc:179-180

## Go habits to drop

46. `for i := 0; i < len(xs); i++` over items: `for x in xs` (rule 1). Index loops stay only for byte cursors (rule 5).
47. `if err != nil { return err }`: `?` (rule 10). `v, ok := m[k]`: match on the `Try` (rule 15).
48. A `found` flag plus `break`: `return` from inside the loop (rule 11).
49. Integer or bool status codes: a tag union (rule 30).
50. Caveat: 44 of his 3,640 commits carry a Claude co-author trailer, so not every line is typed by hand. It is still the code he merged.
