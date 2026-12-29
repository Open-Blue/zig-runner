#!/usr/bin/env bash
# heavy-drift.sh FILE: the tests test_shards.zig's heavy table has the wrong time for, as warnings and in the job's summary.
set -euo pipefail

drift=${1:?}
[[ -s $drift ]] || exit 0
{
	echo "### test_shards.zig's heavy table is out of date"
	echo "Took (s, scaled), table (s), the line to write:"
	echo
	echo '~~~'
	cat "$drift"
	echo '~~~'
} >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
while IFS=$'\t' read -r took table line; do
	echo "::warning title=heavy table out of date::took ${took} s (scaled), table ${table} s; write ${line//%/%25}"
done <"$drift"
