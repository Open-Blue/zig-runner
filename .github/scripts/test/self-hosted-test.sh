#!/usr/bin/env bash
# `zig build test` as the project's own machines run it, with a floor on the tests that passed.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

stop="tests-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop" >&2
log="$(mktemp)"
trap 'rm -f "$log"' EXIT
status=0
jobs=()
[[ ${RUNNER_ARCH:-} == ARM64 ]] && jobs=(-j1)
../.github/scripts/test/memory-peak.sh compile -- zig build test-compile "${jobs[@]}" --summary all 2>&1 | tee "$log" >&2 || status=$?
if ((status == 0)); then
	../.github/scripts/test/memory-peak.sh run -- zig build test "${jobs[@]}" --summary all 2>&1 | tee "$log" >&2 || status=$?
fi
echo "::$stop::" >&2
passed="$(sed -n 's/^\([0-9][0-9]*\) passed;.*/\1/p' "$log" | tail -n 1)"
if ((status == 0 && ${passed:-0} < 900)); then
	echo "${passed:-0} tests passed, fewer than the 900 expected: tests that should run are skipping" >&2
	exit 1
fi
exit "$status"
