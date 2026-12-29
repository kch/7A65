# Fuzzing the parsers

`fuzz.roc` is an app on [roc-star](https://github.com/lukewilliamboswell/roc-star)
0.8.0, a Roc platform that runs typed properties under libFuzzer (Apple
Silicon macOS and Linux x86-64 musl only). It reaches the parsers through
the package `../main.roc`, which lists the modules; an app can't import
modules above its own directory. `tags` itself doesn't use the package.

Two targets, in one binary:

- `tags`: any bytes as a tag region, through `Tags.parse` and `Tags.cover`,
  as the host calls them. Nothing crashes, and the JSON parses
  (`JsonCheck.roc`, an RFC 8259 checker).
- `mpeg`: `Mpeg.stream` on any bytes, with the stretch's size and reach
  taken from the input's first 6 bytes (see `mpeg_input`). Nothing
  crashes, a walk only happens when all of the audio was sent, a walk
  accounts for no more bytes than were sent, a walk with frames has a
  length, and the audio JSON parses.

A property states its claims with `crash`: an `expect` inside a target is
skipped in the fuzz build.

## Running

    ./fuzz.sh                 # builds, then 60 s on each target
    ./fuzz.sh 600 mpeg        # 10 minutes on one

Or by hand, from this directory:

    roc build --fuzz fuzz.roc --output=./fuzz-tags     # about 20 s
    ./fuzz-tags run corpus/tags --target=tags --time=240 --max-input-size=8192
    ./fuzz-tags run corpus/mpeg --target=mpeg --time=240 --max-input-size=16384

`run` checks the seeds, then explores, growing the corpus directory.
Each run writes a report under `.roc-fuzz/reports/`; a failure's input is
in its `failures/`, and the report prints the commands to `show`, `replay`
and `minimize` it. A finding gets a regression `expect` in the parser's
module, from the minimized input. Corpus, reports and the binary are
ignored by git.

`roc test fuzz.roc` checks that the seeds reach their parsers, with every
parser module's tests, and runs the proof at its end: roc-star's `Solve`
shows that `Mpeg.average_rate` neither overflows nor divides by zero for
any input the parser can give it. It takes about a second. Solve runs a
function on its own number type, `Solve.Uint`, so a function it proves is
generic: its annotation names only the arithmetic it uses, which `U64` and
`Uint` both have.
