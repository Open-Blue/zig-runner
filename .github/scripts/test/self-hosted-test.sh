#!/usr/bin/env bash
# `zig build test` as the project's own machines run it, with a floor on the tests that passed.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

stop="tests-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop" >&2
trap 'echo "::$stop::" >&2' EXIT
jobs=()
[[ ${RUNNER_ARCH:-} == ARM64 ]] && jobs=(-j1)
../.github/scripts/test/memory-peak.sh compile -- zig build test-compile "${jobs[@]}" --summary all >&2
ZIG_TEST_MIN_PASSED=1580 ../.github/scripts/test/memory-peak.sh run -- zig build test "${jobs[@]}" --summary all >&2
