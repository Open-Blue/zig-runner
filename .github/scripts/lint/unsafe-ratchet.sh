#!/usr/bin/env bash
# The casts and assertions that skip Zig's checks may go down, never up, without a new baseline.
#
#   unsafe-ratchet.sh [--update | --staged]    --staged reads git's index, as the pre-commit hook does
set -euo pipefail
cd "$(dirname "$0")/../../.."

baseline=.github/scripts/lint/unsafe-ratchet.baseline
constructs=('@bitCast' '@ptrCast' '@alignCast' '@intCast' '@ptrFromInt' 'catch unreachable')

staged=false
[[ ${1:-} != --staged ]] || staged=true

code() { # the lines that are not comments, from the files or git's index
	if $staged; then
		git grep --cached -h -v -E '^[[:space:]]*//' -- 'runner/src/*.zig' 'runner/src/**/*.zig' || true
	else
		find runner/src -name '*.zig' -type f -print0 | xargs -0 grep -h -v -E '^[[:space:]]*//' --
	fi
}

count() {
	code | grep -o -F -- "$1" | wc -l
}

if [[ ${1:-} == --update ]]; then
	{
		echo "# How many times each construct appears in runner/src's code (.github/scripts/lint/unsafe-ratchet.sh)."
		for c in "${constructs[@]}"; do
			printf '%s\t%d\n' "$c" "$(count "$c")"
		done
	} >"$baseline"
	cat "$baseline"
	exit 0
fi

status=0
for c in "${constructs[@]}"; do
	have=$(count "$c")
	want=$(awk -F '\t' -v c="$c" '$1 == c { print $2 }' "$baseline")
	if [[ -z $want ]]; then
		echo "::error file=$baseline::no baseline for '$c'"
		status=1
	elif ((have > want)); then
		echo "::error file=$baseline::'$c' appears $have times in runner/src, more than the baseline's $want: use a checked alternative, or raise the baseline (--update) and say why in the pull request"
		status=1
	elif ((have < want)); then
		echo "'$c': $have, down from $want: lower the baseline (--update) to keep it"
	else
		echo "'$c': $have"
	fi
done
exit "$status"
