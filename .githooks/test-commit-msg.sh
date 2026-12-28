#!/bin/sh
# Runs the commit-msg hook on subjects it must take and ones it must
# refuse, and fails when it gets one wrong.
set -e
cd "$(dirname "$0")"
msg=$(mktemp)
trap 'rm -f "$msg"' EXIT
failed=0
check() {
	want=$1
	shift
	printf '%s\n' "$@" > "$msg"
	if sh ./commit-msg "$msg" 2>/dev/null; then got=pass; else got=fail; fi
	if [ "$got" != "$want" ]; then
		echo "test-commit-msg: \"$1\" should $want" >&2
		failed=1
	fi
}
check pass "host: show the audio"
check pass "regions, host: find more tags"
check pass "fixup! host: show the audio"
check pass "Merge branch 'past-info'"
check pass "Merge remote-tracking branch 'origin/master' into past-info"
check pass 'Revert "host: show the audio"' "" "This reverts commit 0123456789abcdef."
check fail "Host: show the audio"
check fail "host: show the audio."
check fail "Merge the two readers"
check fail "Revert the reader"
check fail "host: show the audio" "" "$(printf '%073d' 0)"
exit $failed
