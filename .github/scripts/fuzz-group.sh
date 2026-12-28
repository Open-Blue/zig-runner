#!/usr/bin/env bash
# Several fuzz targets of runner/src/testing/fuzz.zig, one after another in one job (the analysis
# workflow's Fuzz):
#
#   fuzz-group.sh OUT [RUNS] <LIST
#
# LIST has a target to a line, `TARGET = RUNS` ("YAML = 5M"); empty lines and lines starting with
# `#` are notes. RUNS, when given and not empty, replaces every line's own. Each target goes through
# zig-fuzz.sh with 30 minutes of its own, and leaves what it found in OUT/TARGET (its spaces as
# dashes).
#
# The first target compiles them all, and the rest only run (zig-fuzz.sh). A target that fails does
# not stop the ones after it: the job fails at the end, with every failure named.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: fuzz-group.sh OUT [RUNS] <LIST}
override=${2:-}

failed=()
results=()
while IFS= read -r line; do
	[[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
	if [[ ! $line =~ ^[[:space:]]*([^=]*[^=[:space:]])[[:space:]]*=[[:space:]]*([0-9]+[KkMm]?)[[:space:]]*$ ]]; then
		echo "::error::fuzz-group.sh: not \"TARGET = RUNS\": $line"
		exit 2
	fi
	target=${BASH_REMATCH[1]}
	runs=${override:-${BASH_REMATCH[2]}}
	started=$SECONDS
	result=ok
	# Its own stdin: the list is this loop's.
	if ! "$here/zig-fuzz.sh" "$target" "$runs" 30 "$out/${target// /-}" </dev/null; then
		result=FAILED
		failed+=("$target")
	fi
	results+=("$(printf '%-36s %6s runs %5d s  %s' "$target" "$runs" $((SECONDS - started)) "$result")")
done

if ((${#results[@]} == 0)); then
	echo "::error::fuzz-group.sh: no target in the list"
	exit 2
fi
printf '%s\n' "" "The group's targets:" "${results[@]}"
if ((${#failed[@]} > 0)); then
	printf -v names '%s, ' "${failed[@]}"
	echo "::error title=fuzz::${#failed[@]} of ${#results[@]} targets failed: ${names%, }"
	exit 1
fi
