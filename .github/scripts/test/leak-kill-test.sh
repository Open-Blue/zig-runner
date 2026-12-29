#!/usr/bin/env bash
# A killed test cannot clean up after itself: checks that the next run does (zig-test.sh, ZIG_TEST_KILL_CHECK=1).
set -euo pipefail
shards=$(realpath "$1")
bin=$(realpath "$2")
mkdir -p .zig-cache
scratch=$(mktemp -d "$PWD/.zig-cache/kill-test.XXXXXX")
pid=
cleanup() {
	[[ -z $pid ]] || kill -9 "$pid" 2>/dev/null || true
	find "$scratch" -mindepth 1 -delete 2>/dev/null || true # by descriptor: the chain is too deep to name
	rmdir "$scratch" 2>/dev/null || true
}
trap cleanup EXIT
cd "$scratch"

ZIG_TEST_FULL=1 "$bin" >"$scratch/first.log" 2>&1 & # the deepest chain, so there is time to kill it
pid=$!
tries=0
until [[ -n $(find .zig-cache/tmp -mindepth 300 -maxdepth 300 -type d -print -quit 2>/dev/null) ]]; do
	if ! kill -0 "$pid" 2>/dev/null; then
		cat "$scratch/first.log" >&2
		echo "leak-kill-test: the test ended before its chain was deep (skipped here?), so the check checks nothing" >&2
		pid=
		exit 1
	fi
	tries=$((tries + 1))
	if ((tries > 3000)); then
		echo "leak-kill-test: no chain of 300 directories after 10 minutes" >&2
		exit 1
	fi
	sleep 0.2
done
kill -9 "$pid"
wait "$pid" 2>/dev/null || true
pid=
if [[ -z $(find .zig-cache/tmp -mindepth 1 -maxdepth 1 -print -quit) ]]; then
	echo "leak-kill-test: the killed test left nothing, so the check checks nothing" >&2
	exit 1
fi

if ! ZIG_TEST_SWEEP_AGE_S=0 "$shards" "$bin" >"$scratch/second.log" 2>&1; then
	cat "$scratch/second.log" >&2
	echo "leak-kill-test: the run after the kill failed" >&2
	exit 1
fi
if ! grep -q 'left by an earlier run' "$scratch/second.log"; then
	cat "$scratch/second.log" >&2
	echo "leak-kill-test: the run after the kill did not remove what it left" >&2
	exit 1
fi
if [[ -n $(find .zig-cache/tmp -mindepth 1 -print -quit) ]]; then
	echo "leak-kill-test: something is left under .zig-cache/tmp after the second run" >&2
	exit 1
fi
echo "leak-kill-test: a killed test's chain was removed by the next run" >&2
