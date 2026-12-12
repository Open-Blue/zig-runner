#!/usr/bin/env bash
# Runs one of .githooks/checks.sh's checks, as both hook runners do, or by hand:
#
#   .githooks/lib/check.sh HOOK NAME           e.g. .githooks/lib/check.sh pre-push shfmt
#   .githooks/lib/check.sh --skip HOOK NAME    succeeds when the check would be skipped: no changed
#                                              file matches its when= (lefthook's `skip: run:`)
#
# From the root of the tree being checked. Its output is kept, and shown only when it fails: the
# last 60 lines, and where the rest is. When it passes, the lines matching its show= (the tests'
# count, the files a formatter changed), if it has one. PRE_PUSH_VERBOSE=1 shows the whole output either way.
#
# The changed files are read from $ZR_CHANGED (a file, one path per line), which the hooks set. By
# hand, without it: what this branch changed since it left main, and what is not committed yet.
set -uo pipefail
# shellcheck source=.githooks/lib/load.sh
. "$(dirname "$0")/load.sh"

skip=false
[[ ${1:-} == --skip ]] && skip=true && shift
(($# == 2)) || {
	echo "usage: check.sh [--skip] HOOK NAME" >&2
	exit 2
}
load_checks "$1"
i=$(check_index "$2")
[[ -n $i ]] || {
	echo "check.sh: $1 has no check \"$2\"; checks.sh lists: ${c_names[*]}" >&2
	exit 2
}
if [[ -z ${ZR_CHANGED:-} ]]; then
	ZR_CHANGED=$(changed_by_hand)
	trap 'rm -f "$ZR_CHANGED"' EXIT
fi
export ZR_CHANGED

if $skip; then
	[[ -n ${c_whens[i]} ]] && ! grep -qE "${c_whens[i]}" "$ZR_CHANGED"
	exit
fi

log=$(mktemp -t "zr-check.XXXXXX")
bash -o pipefail -c "${c_runs[i]}" >"$log" 2>&1
status=$?
if [[ ${PRE_PUSH_VERBOSE:-} == 1 ]]; then
	cat "$log"
elif ((status)); then
	lines=$(wc -l <"$log")
	if ((lines > 60)); then
		echo "… the last 60 of $lines lines (all of them: $log)"
		tail -n 60 "$log"
		exit "$status"
	fi
	cat "$log"
elif [[ -n ${c_shows[i]} ]]; then
	grep -E "${c_shows[i]}" "$log"
fi
rm -f "$log"
exit "$status"
