#!/usr/bin/env bash
# Runs one of .githooks/checks.sh's checks.
#
#   check.sh HOOK NAME           for example: check.sh pre-push shfmt
#   check.sh --skip HOOK NAME    succeeds when this change does not need the check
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
	[[ -n $(not_needed "$i") ]]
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
