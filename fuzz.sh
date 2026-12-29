#!/bin/sh
# Builds the fuzz targets and runs each for a while; see fuzz/README.md.
#
#   ./fuzz.sh                    60 s on each target
#   ./fuzz.sh SECONDS [TARGET]   that long, on one target or each
#
# Not part of build.sh: the fuzz build alone takes about 20 s.
set -e
cd "$(dirname "$0")/fuzz"
seconds=${1:-60}
targets=${2:-tags mpeg}
roc check fuzz.roc
# roc build writes the binary even when the code has type errors.
rm -f fuzz-tags
roc build --fuzz fuzz.roc --output=./fuzz-tags
for t in $targets; do
  mkdir -p "corpus/$t"
  ./fuzz-tags run "corpus/$t" --target="$t" --time="$seconds" --max-input-size=16384
done
