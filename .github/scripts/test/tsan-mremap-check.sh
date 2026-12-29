#!/usr/bin/env bash
# ThreadSanitizer sees `mremap` through runner/src/tsan_mremap.zig.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

: >"$scratch/empty.zig"
build() { # name module
	zig build-exe -lc -fsanitize-thread --dep mremap -Mroot=tools/tsan_mremap_check.zig \
		-fsanitize-thread -Mmremap="$2" -femit-bin="$scratch/$1"
}
build without "$scratch/empty.zig" &
without=$!
build with src/tsan_mremap.zig
wait "$without"

status=0
expect() { # reported|clean binary case what-it-means
	local want=$1 bin=$2 case=$3 rc=0 got
	TSAN_OPTIONS="exitcode=66" "$scratch/$bin" "$case" >"$scratch/log" 2>&1 || rc=$?
	got=broken
	if grep -q "^$case: done" "$scratch/log"; then
		if ((rc == 0)); then got=clean; fi
		if ((rc == 66)) && grep -q "WARNING: ThreadSanitizer: data race" "$scratch/log"; then got=reported; fi
	fi
	echo "tsan-mremap-check.sh: $case, $bin the interceptor: $got (wanted $want)"
	if [[ $got != "$want" ]]; then
		echo "::error::tsan-mremap-check.sh: $4"
		cat "$scratch/log"
		status=1
	fi
}
expect reported without stack "ThreadSanitizer no longer needs runner/src/tsan_mremap.zig: remove it, its import in main.zig and this check"
expect clean with stack "a buffer moved by mremap is still checked against what was at its address before"
expect reported with race "runner/src/tsan_mremap.zig hides a real race"
exit "$status"
