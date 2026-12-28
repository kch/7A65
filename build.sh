#!/bin/sh
# Builds tags: checks and tests the Roc parser, regenerates the C glue header,
# builds the Roc archive, then the Go binary, and runs the Go tests.
#
#   ./build.sh           a fast build for working on it (Roc --opt=size, ~3 s)
#   ./build.sh release   optimized for speed (Roc --opt=speed, ~19 s)
#
# Both give the same output; the release binary uses about half the CPU.
# Roc's quickest mode, --opt=dev, builds an archive Apple's linker rejects
# on 0.1.0 ("pointer not aligned").
set -e
cd "$(dirname "$0")"
case "${1:-}" in
  "") opt=size ;;
  release) opt=speed ;;
  *) echo "usage: ./build.sh [release]" >&2; exit 64 ;;
esac
roc check app.roc
# Checks.roc holds compile-time checks of the fixed tables; nothing imports
# it, so it is checked on its own.
roc check Checks.roc
roc test Bytes.roc
roc test Model.roc
roc test Id3.roc
roc test Tags.roc
roc test Ape.roc
roc test Lyrics3.roc
roc test Flac.roc
roc test Mp4.roc
roc test Mpeg.roc
roc test Audio.roc
roc test Traktor.roc
roc test JsonOut.roc
roc test Names.roc
# The claims in the Roc notes that running code can check.
.agents/checks/check-notes.sh
# The commit-msg hook takes and refuses the subjects it should.
.githooks/test-commit-msg.sh
# The glue spec isn't in the release tarball; it comes from Roc's source at
# the same tag (AGENTS.md, "Setting up Roc").
roc glue "${ROC_SRC:-$HOME/src/roc}/src/glue/src/CGlue.roc" glue platform/main.roc
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) target=arm64mac ;;
  Darwin-x86_64) target=x64mac ;;
  Linux-aarch64) target=arm64musl ;;
  Linux-x86_64) target=x64musl ;;
  *) echo "build.sh: no Roc target for this machine" >&2; exit 1 ;;
esac
mkdir -p "lib/$target"
roc build app.roc --opt="$opt" --output="$PWD/lib/$target/libapp.a"
cd host
# Go's build cache doesn't see the Roc archive change, so a generated file
# carrying its hash makes Go relink when it does.
printf 'package main\n\nconst rocArchive = "%s"\n' "$(shasum -a 256 "../lib/$target/libapp.a" | cut -c1-16)" > roc_archive.go
go build -o ../tags .
cd ..
go test ./host/... ./regions/...
