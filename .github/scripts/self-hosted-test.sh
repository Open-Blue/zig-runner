#!/usr/bin/env bash
# The tests on one of the project's own runners (prod, or the pre-prod pool: docs/CI.md, "Where
# jobs run"), where a step is a native sandbox: `zig build test`, whose cache the runner may keep,
# as developers build. GitHub's runners call zig-test.sh instead (their cache always starts empty).
#
#   self-hosted-test.sh
#
# - The compile and the run apart, each with the memory peak it reached, as one `memory-peak:` line
#   (memory-peak.sh): the Pi's compile has peaked within a few percent of its job's 3.1 GB limit
#   and killed one run. `test` after `test-compile` only runs.
# - On ARM64 (the Pi), -j1 compiles the tests and the runner one after the other: together they
#   peak at about 1.7 GB, one at a time about 1 GB, so two jobs fit under its 4 GB cap instead of
#   queueing behind its memory gate. Each job takes about 25 s longer, and the pool finishes about
#   38% more of them.
# - The tests' output is only text to the job, never its workflow commands: the native backend's
#   tests write `##[error]` lines into their jobs' logs (the process and memory limits), which would
#   otherwise become the job's annotations (zig-test.sh does the same for its own runs).
# - A floor on the tests that passed (as the overlayfs step's, ZIG_TEST_MIN_PASSED): the native
#   backend's tests skip, not fail, where their sandboxes cannot be made, as in a native step
#   (Docker's seccomp refuses their namespaces), so ZIG_RUNNER_REQUIRE_NATIVE cannot be asked for
#   here, and a mistake that skips them, or most tests, would otherwise stay green. 1086 pass with
#   the native and database tests skipped (a machine that cannot make sandboxes, 2026-11-13; 1234
#   in all); 900 leaves room for tests that differ by architecture.
set -euo pipefail
cd "$(dirname "$0")/../../runner"

stop="tests-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop" >&2
log="$(mktemp)"
trap 'rm -f "$log"' EXIT
status=0
jobs=()
[[ ${RUNNER_ARCH:-} == ARM64 ]] && jobs=(-j1)
../.github/scripts/memory-peak.sh compile -- zig build test-compile "${jobs[@]}" --summary all 2>&1 | tee "$log" >&2 || status=$?
if ((status == 0)); then
	../.github/scripts/memory-peak.sh run -- zig build test "${jobs[@]}" --summary all 2>&1 | tee "$log" >&2 || status=$?
fi
echo "::$stop::" >&2
passed="$(sed -n 's/^\([0-9][0-9]*\) passed;.*/\1/p' "$log" | tail -n 1)"
if ((status == 0 && ${passed:-0} < 900)); then
	echo "${passed:-0} tests passed, fewer than the 900 expected: tests that should run are skipping" >&2
	exit 1
fi
exit "$status"
