#!/usr/bin/env bash
# Repeats the concurrency tests under CPU and memory load.
#
#   zig-stress.sh ROUNDS OUT
set -euo pipefail
rounds=${1:?usage: zig-stress.sh ROUNDS OUT}
out=${2:?usage: zig-stress.sh ROUNDS OUT}
cd "$(dirname "$0")/../../../runner"

# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh
# shellcheck source=.github/scripts/test/zig-race-tests.sh
. ../.github/scripts/test/zig-race-tests.sh

scratch=$(mktemp -d)
load=
end() {
	if [[ -n $load ]]; then kill -- "-$load" 2>/dev/null || true; fi
	wait
	rm -rf "$scratch"
}
trap end EXIT
race_build "$scratch"
mkdir -p "$out"

setsid "${STRESS_NG:-stress-ng}" --cpu "$(nproc)" --vm 2 --vm-bytes 50% --timeout 0 --quiet &
load=$!
sleep 2
kill -0 "$load" || {
	echo "::error title=Stress::stress-ng did not start"
	exit 1
}

stop="stress-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
started=$SECONDS
for ((round = 1; round <= rounds; round++)); do
	log=$scratch/round-$round.log
	t=$SECONDS
	status=0
	echo "::group::round $round/$rounds"
	echo "::stop-commands::$stop"
	timeout --kill-after=10 300 "$race_test" >"$log" 2>&1 &
	testing=$!
	tail -n +1 -f --pid="$testing" "$log" 2>/dev/null & # not a pipe: a process the tests left would hold it open
	showing=$!
	wait "$testing" || status=$?
	wait "$showing" || true
	echo "::$stop::"
	echo "::endgroup::"
	echo "round $round/$rounds: exit $status in $((SECONDS - t)) s, $(tail -n 1 "$log")"
	((status == 0)) && continue
	cp "$log" "$out/"
	failed=$(awk '/^[0-9]+\/[0-9]+ /{t=$0; sub(/\.\.\..*/, "", t)} /FAIL \(/{print t}' "$log" | paste -sd ';' -)
	((status == 124)) && failed="a test hung past 300 s (the last one started above)"
	echo "::error title=Stress::round $round of $rounds failed under load (exit $status): ${failed:-see the log}"
	exit 1
done
echo "Stress: $rounds rounds passed under load in $((SECONDS - started)) s"
