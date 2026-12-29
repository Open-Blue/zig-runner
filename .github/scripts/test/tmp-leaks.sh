#!/usr/bin/env bash
# Fails if the tests left anything in runner/.zig-cache/tmp.
set -euo pipefail
tmp=${1:-"$(dirname "$0")/../../../runner/.zig-cache/tmp"}
[[ -d $tmp ]] || exit 0
status=0
nl=$'\n'
left=$(find "$tmp" -mindepth 1 -maxdepth 1 -printf '%P\n' | head -10)
if [[ -n $left ]]; then
	echo "tmp-leaks: left under $tmp (the first ten):" >&2
	echo "  ${left//$nl/$nl  }" >&2
	status=1
fi
deep=$(find "$tmp" -mindepth 33 -type d -printf '%d %P\n' | cut -c1-120 | head -10)
if [[ -n $deep ]]; then
	echo "tmp-leaks: directories deeper than 32 levels (depth, then the start of the path):" >&2
	echo "  ${deep//$nl/$nl  }" >&2
	status=1
fi
((status == 0)) || find "$tmp" -mindepth 1 -delete
exit "$status"
