# Roc and Go interop (Roc 0.1.0)

(Written while choosing the design for cdb-shell, the larger music program
this reader comes from. The spike it measures is not in this repository; the
findings about the Go host and Roc archive apply here as they are.)

Checked against Roc 0.1.0 (source at `~/src/roc`, tag 0.1.0), Go 1.27.4,
Apple Silicon macOS, 2026-12-27. Spike code lives in the scratchpad
`/private/tmp/claude-501/s/905566159508/scratchpad/roc-go/` (not durable).

## Answers

1. Go as the platform host: works. A Go program can supply every host symbol through cgo. Hosts use the "symbol ABI": the host defines `roc_alloc`, `roc_dealloc`, `roc_realloc`, `roc_dbg`, `roc_expect_failed`, `roc_crashed` as plain C functions (`src/builtins/host_abi.zig`, `ExternHostFns`), plus one C symbol per hosted function, named in the platform header's `hosted` section. Roc exports one C symbol per `provides` entry. No Go host ships in `~/src/roc`, though `test/dylib/platform/host_hosted.zig` names "a Go c-archive" as a supported host shape. Upstream: `lukewilliamboswell/roc-platform-template-go` 0.2.0 (Go c-archive host, Roc links the exe). Its hello_world builds and runs on 0.1.0 here, and 0.1.0's glue generator emits a header byte-identical to the one it ships.
2. Layouts: you don't hand-write them. `roc glue ~/src/roc/src/glue/src/CGlue.roc OUT platform/main.roc` writes `roc_platform_abi.h`, with natural C signatures for provided and hosted functions, record structs, tag unions with constructors, and static asserts. `RocStr` and `RocList` are 3 words. Small strings (under 24 bytes) are stored inline, with the length in the last byte ORed with 0x80. Heap data has its refcount in the word just before it, and refcount 0 marks static data. Lists of refcounted elements store the element count 2 words before the data. Record fields are reordered by alignment, then name. A tag union is a payload followed by a tag byte. Evidence: the spike's header, `src/glue/README.md`, `src/builtins/str.zig`, `src/builtins/utils.zig:961`.
3. Sharing a process: works with limits. Refcounts are atomic by default (`src/builtins/utils.zig:339`, `docs/langref/expressions.md:63`). The compiled app installs no signal handlers and has no global state. Spike: 8 goroutines calling Roc at once, with forced GCs, gave correct results. The cgo pointer rules are met, because Roc values live in C `malloc` memory and Go passes only pointer-free buffers for the length of a call.
4. Roc as a library: there is no `roc build --lib` in 0.1.0. The platform header picks the output per target: `output: Exe | Archive | Shared` (`docs/langref/modules.md`, "The `output` field"; `test/archive/`, `test/dylib/`). `Archive` with `inputs: [app]` builds a 14 KB `.a` (`--opt=speed`) or a 400 KB `.a` (`--opt=dev`, builtins bundled). It leaves only the `roc_*` and hosted symbols undefined. Go links it with `#cgo LDFLAGS: ${SRCDIR}/lib/arm64mac/libapp.a`, and `go build` does the final link.
5. Cost per call: a trivial Go to Roc call (`I64 -> I64`) takes 23.4 ns on arm64 and 34 ns on x86_64 under Rosetta. A Roc to Go hosted callback takes about 44 ns. That is the Roc phase with a stub callback (4.65 ms) minus the same phase with no Go call (2.46 ms), over 50k calls. Values go in by C ABI: scalars in registers, `RocStr` and `RocList` by value, and ownership moves to the callee.
6. Go called from Roc: hosted functions must be effectful. `regex_match : Str, Str -> Bool` fails with "hosted function must be effectful" (tried; also `docs/langref/modules.md`, "Hosted type modules"). So any Roc function that calls Go must end in `!`, cannot be called from pure code, and cannot run inside `expect`.
7. Callback path: Roc closures can go to Go. A provided function returns `Box(a -> b)`, and Go calls it through the erased-callable ABI, which CGlue emits (`test/provided-callable-host/`). The other way does not work: there is no supported way to pass a Go function into Roc as a value. Provided functions can be pure (`add_one : I64 -> I64` in the spike).
8. Subprocess: works without cgo. 50k tracks as JSON lines (6.8 MB) take 47 ms per run (first run 205 ms, cold exec). The Roc child alone takes 44.5 ms; `cat` of the same input takes 3.9 ms. Roc's `Json.parse` is the cost, about 0.9 µs per row. Missing ints were sent as absent fields (`omitempty`) into `?:` fields.
9. Packaging: `go build` stays one command once `libapp.a` is built. Rebuilding the archive takes 0.2 s (`roc build app.roc --output=…/libapp.a`), which fits a `go generate` step. One cosmetic warning comes with it: `ld: warning: no platform load command found in libapp.a`.
10. Cross-compiling: on this Mac, `roc build --target=` built archives for x64mac, arm64musl and x64musl. glibc targets refuse to build ("only available on Linux"), but the musl archive linked into a glibc Go build. Go then cross-linked with `CC="zig cc -target aarch64-linux-musl"` (static ELF), `-target aarch64-linux-gnu` and `clang -arch x86_64`. The x86_64 Mac binary ran. The Linux binaries were linked but not run (no Linux VM running).
11. Roc's linking: there is no surgical linker for native targets in 0.1.0, and no `--linker` flag. `Exe` and `Shared` link with Roc's bundled LLD, using only the platform's listed inputs plus libSystem on macOS. `Archive` skips Roc's linker entirely.

## Spike

Under `roc-go/inproc/`:
- `platform/main.roc`: requires `check! : List(Track) => List(Issue)` and `add_one`, `depth` (pure); `hosted { "roc_host_regex_match": Host.regex_match! }`; target `arm64mac: { inputs: [app], output: Archive }` (also x64mac, arm64musl, x64musl).
- `app.roc`: loops over tracks, calls `Host.regex_match!` per title, and reports placeholder titles, missing or odd years, and missing track numbers.
- `glue/roc_platform_abi.h`: generated by CGlue.
- `host/roc_runtime.c`: about 130 lines of C. It holds the malloc allocator, `roc_crashed` (exits 70), the hosted C wrapper that calls the Go export, `RocStr` construction and release, and `cdb_build_tracks` (one C call builds the whole `List(Track)` from a Go byte buffer).
- `host/main.go`: `Check([]Track) []Issue`, a Go `regexp` cache behind `//export goRegexMatch`, and the benchmarks. `host/risk.go` holds the failure probes.
- `build.sh`: `roc check`, `roc glue`, `roc build --output=lib/arm64mac/libapp.a`, `go build`, run.

Output (`./spike -phases`):
- `issue track=0 placeholder title: Track 01`, `issue track=1 no year`, `issue track=1 no track number on X`
- `roc_add_one x10000000: 234ms (23.4 ns/call)`
- `check 50000 tracks: 11.4-14.3 ms, 20000 issues, 50000 regex callbacks`
- phases: Go packing 2.1-4.2 ms, C list building 2.1-2.8 ms, Roc 6.7-7.3 ms, decoding and freeing 0.5 ms
- with a stub regex: Roc 4.6 ms. With no Go call at all: Roc 2.5 ms.
- `--opt=dev` archive: Roc 18 ms, total 24-26 ms
- `-par 8`: 8 goroutines x 4 checks in 175 ms, 640000 issues, all correct
- `leak`: 400 checks, 0 live Roc allocations after each one, Go heap flat at 8 MB

Where it breaks:
- An integer overflow in Roc calls `roc_crashed`, and the process exits (`[roc crashed] Integer addition overflowed`, exit 70). A Go panic cannot unwind through Roc frames, so in-process recovery is impossible.
- Non-tail recursion deeper than about 100k frames overflows the stack: 100k works, 150k fails. The result is SIGSEGV and "signal arrived during cgo execution", which kills the whole Go process. The main thread and other threads fail at the same depth.

Subprocess, under `roc-go/subproc/`: the platform has `Io.read_line!` and `Io.write_line!` on a 40-line C host. `driver/main.go` streams JSON lines in and reads them out. Commands: `roc build app.roc --output=checker`, then `./driver-bin ./checker`.

Exe route, under `roc-go/exe-route/` (a copy of the upstream template): `go build -buildmode=c-archive -tags netgo,osusergo -o platform/targets/arm64mac/libhost.a`, then `roc build examples/hello_world/main.roc` prints `Hello, World!`.

## Recommendation

Use the Archive route. Go owns `main` and `go build`, and Roc compiles to `libapp.a` per target.

Keep the Roc core pure. Provided functions like `check_albums : List(Track) -> List(Issue)` stay testable with `expect`.

Do regex and fuzzy matching in Go and pass the results in as fields. Keep a hosted callback, about 44 ns per call, only for the rare check that needs one. Any function that uses it becomes `!` and cannot be tested with `expect`.

Generate the header with CGlue on every Roc upgrade, and keep the hand-written C marshalling small: one build call and one free call per batch.

Use the subprocess route only for user-supplied functions (the JSON lines layer in the notes). At 47 ms per 50k rows it is fine for interactive use.

Still open or risky:
- A Roc crash or a deep recursion takes down the whole cdb-shell process. Write checks with `for` loops and folds, and use the `_try` arithmetic. If isolation matters, re-exec the same binary as a child for Roc work.
- The ABI is not stable before 1.0. Field order is chosen by the compiler, and the hand-written `RocStr` and `RocList` construction must track `str.zig` and `list.zig`. CGlue's C output has record and tag helpers but no `RocStr` or `RocList` constructors.
- `CGlue.roc` is not in the 0.1.0 macOS tarball. Take it from `~/src/roc/src/glue/src/` at the matching tag.
- Go functions cannot be passed into Roc as values.
- Hot reload does not apply in-process (it exists only for `roc FILE`).
- glibc archives build only on Linux. Use the musl archive, which links into glibc Go builds.
- The Linux binaries were linked but not run.
- The Exe route (Go c-archive host, Roc links) works, but it hands the final link to Roc and needs curated linker inputs for Linux, Windows and macOS frameworks. Don't use it for cdb-shell.
