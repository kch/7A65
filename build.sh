#!/bin/sh
# Builds tags: checks and tests the Roc parser, regenerates the C glue header,
# builds the Roc archive, then the Go binary, and runs the Go tests.
set -e
cd "$(dirname "$0")"
roc check app.roc
roc test Bytes.roc
roc test Model.roc
roc test Id3.roc
roc test Tags.roc
roc test Ape.roc
roc test Lyrics3.roc
roc test Flac.roc
roc test Mp4.roc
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
roc build app.roc --output="$PWD/lib/$target/libapp.a"
cd host
# Go's build cache doesn't see the Roc archive change, so a generated file
# carrying its hash makes Go relink when it does.
printf 'package main\n\nconst rocArchive = "%s"\n' "$(shasum -a 256 "../lib/$target/libapp.a" | cut -c1-16)" > roc_archive.go
go build -o ../tags .
go test ./...
