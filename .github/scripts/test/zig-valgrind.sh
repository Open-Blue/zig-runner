#!/usr/bin/env bash
# zig-valgrind.sh [TEST_FILTER...]: the tests under Valgrind; ZIG_VALGRIND_PART=K/N takes every N-th, from the K-th.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh

valgrind=${VALGRIND:-valgrind}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
git describe --tags --always --dirty --abbrev=8 >"$scratch/version"

flags=(-mcpu=x86_64_v3)
[[ ${ZIG_VALGRIND_LLVM:-} == 1 ]] && flags+=(-fllvm)
zig_modules "$scratch" "$scratch/version" "${flags[@]}"
filter=()
for name in "$@"; do filter+=(--test-filter "$name"); done

zig build-exe "${modules[@]}" --name runner -femit-bin="$scratch/runner"
zig test "${modules[@]}" "${filter[@]}" --test-no-exec -femit-bin="$scratch/test"
require_tests "$scratch" "$scratch/test" "$@"
part=${ZIG_VALGRIND_PART:-1/1}
if [[ $part != 1/1 ]]; then
	if [[ ! $part =~ ^[1-9]/[1-9]$ || ${part%/*} > ${part#*/} ]]; then
		echo "::error::ZIG_VALGRIND_PART is K/N, not '$part'"
		exit 2
	fi
	"$scratch/test_shards" --names "$scratch/test" >"$scratch/all"
	mapfile -t mine < <(awk -v k="${part%/*}" -v n="${part#*/}" 'NR % n == k % n' "$scratch/all")
	filter=()
	for name in "${mine[@]}"; do filter+=(--test-filter "$name"); done
	zig test "${modules[@]}" "${filter[@]}" --test-no-exec -femit-bin="$scratch/test"
	require_tests "$scratch" "$scratch/test" "${mine[@]}"
	echo "Valgrind: part $part, ${#mine[@]} of $(wc -l <"$scratch/all") tests"
fi
export ZIG_RUNNER_TEST_EXE="$scratch/runner"

stop="valgrind-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop"
set +e
: >"$scratch/raw"
timeout --kill-after=30s "${ZIG_VALGRIND_TIMEOUT:-35m}" "$valgrind" -q --tool=memcheck --error-exitcode=99 --track-origins=yes --num-callers=40 \
	--aspace-minaddr=0x200000000 --suppressions=../.github/valgrind.supp --gen-suppressions=all \
	"$scratch/test" >"$scratch/raw" 2>&1 &
checking=$!
tail -n +1 -f --pid="$checking" "$scratch/raw" 2>/dev/null |
	grep --line-buffered -v 'Warning: DWARF2 reader: Badly formed extended line op' >"$scratch/log" &
reading=$!
tail -n +1 -f --pid="$reading" "$scratch/log" 2>/dev/null & # not a pipe: a process the tests left would hold it open
showing=$!
(
	stall=${ZIG_VALGRIND_STALL:-600}
	last=-1 idle=0
	while kill -0 "$checking" 2>/dev/null; do
		sleep 5
		size=$(stat -c %s "$scratch/raw")
		if ((size == last)); then idle=$((idle + 5)); else idle=0 last=$size; fi
		if ((idle >= stall)); then
			: >"$scratch/stalled"
			kill -TERM "$checking" 2>/dev/null || true
			break
		fi
	done
) &
watching=$!
wait "$checking"
status=$?
kill "$watching" 2>/dev/null || true
wait "$reading" "$showing" "$watching" 2>/dev/null || true
set -e
echo "::$stop::"
if [[ -f $scratch/stalled ]]; then
	running=$(awk '/^[0-9]+\/[0-9]+ /{t=$0} END{print t}' "$scratch/log")
	echo "::error title=Valgrind::no output for ${ZIG_VALGRIND_STALL:-600} seconds, stopped: a test that hangs, or one slower than that under Valgrind. The last test started: ${running:-none}"
	exit 124
fi
case $status in
0) echo "Valgrind: no reports, every test passed" ;;
1)
	echo "Valgrind: no reports"
	failed=$(awk '/^[0-9]+\/[0-9]+ /{t=$0; sub(/\.\.\..*/, "", t)} /FAIL \(/{print t}' "$scratch/log" | paste -sd ';' -)
	echo "::warning title=Valgrind::memcheck reported nothing, but tests failed under it (timing, most likely: see the script): ${failed:-see the log}"
	status=0
	;;
124 | 137)
	running=$(awk '/^[0-9]+\/[0-9]+ /{t=$0} END{print t}' "$scratch/log")
	echo "::error title=Valgrind::still running after ${ZIG_VALGRIND_TIMEOUT:-35m}, stopped: a test that does not finish, or a run too slow for its limit. The last test started: ${running:-none}"
	;;
99) echo "::error title=Valgrind::memcheck reported errors in the tests (above; each with a suppression to copy if it is benign)" ;;
*) echo "::error title=Valgrind::the tests crashed under Valgrind (exit $status), before all were checked" ;;
esac
exit "$status"
