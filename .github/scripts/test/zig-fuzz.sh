#!/usr/bin/env bash
# Fuzzes one target of runner/src/testing/fuzz.zig.
#
#   zig-fuzz.sh TARGET RUNS MINUTES [OUT]    what it finds goes to OUT
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

target=${1:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
runs=${2:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
minutes=${3:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
out=${4:-${RUNNER_TEMP:-/tmp}/fuzz}
cache=${ZIG_LOCAL_CACHE_DIR:-.zig-cache}
mkdir -p "$out"
rm -f "$cache"/f/crash "$cache"/f/in*
rm -rf "$cache/v"

for attempt in 1 2 3; do
	zig build --fetch && break
	((attempt < 3)) || exit 1
	echo "::warning::fetching the packages failed (attempt $attempt of 3): trying again"
	sleep $((attempt * 15))
done

corpus_files=$({ find -L "$cache/f" -type f 2>/dev/null || true; } | wc -l)
corpus_bytes=$({ find -L "$cache/f" -type f -printf '%s\n' 2>/dev/null || true; } | awk '{ s += $1 } END { print s + 0 }')
echo "fuzz: $target: $runs runs asked, $minutes minutes allowed, from corpora of $corpus_files files, $corpus_bytes bytes"
started=$SECONDS

stop="fuzz-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop"
status=0
case $runs in
*[Kk]) total=$((${runs%[Kk]} * 1000)) ;;
*[Mm]) total=$((${runs%[Mm]} * 1000000)) ;;
*) total=$runs ;;
esac
chunk=1000000
: >"$out/log"
done_runs=0
remaining=$total
number=0
while ((remaining > 0)); do
	n=$((remaining < chunk ? remaining : chunk))
	number=$((number + 1))
	left=$((minutes * 60 - (SECONDS - started)))
	if ((left <= 0)); then
		status=124
		break
	fi
	chunk_started=$SECONDS
	chunk_status=0
	timeout --kill-after=30 "$left" \
		zig build test -Dllvm -Dtest-filter="fuzz: " -Dfuzz-target="$target" --fuzz="$n" 2>&1 | tee "$out/chunk.log" ||
		chunk_status=$?
	cat "$out/chunk.log" >>"$out/log"
	got=$(awk '/^Runs: / { print $4 - $2; exit }' "$out/chunk.log" 2>/dev/null || true)
	echo "fuzz: $target: chunk $number: ${got:-no count} of $n runs in $((SECONDS - chunk_started)) s, load $(cut -d' ' -f1 /proc/loadavg), $((SECONDS - started)) s in (exit $chunk_status)"
	done_runs=$((done_runs + ${got:-0}))
	if ((chunk_status != 0)); then
		status=$chunk_status
		break
	fi
	[[ -e "$cache/f/crash" ]] && break
	grep -q '^error: ' "$out/chunk.log" && break
	remaining=$((remaining - n))
done
echo "::$stop::"
echo "fuzz: $target: $done_runs runs in $((SECONDS - started)) s (exit $status)"

if ((status == 0)) && [[ ! -e "$cache/f/crash" ]] && ! grep -q '^error: ' "$out/log"; then # zig build --fuzz exits 0 on a failure too
	echo "fuzz: $target: $runs runs, nothing found"
	exit 0
fi
if ((status == 124 || status == 137)); then
	cp "$cache"/f/in* "$out/" 2>/dev/null || true
	echo "::error title=fuzz: $target::did not finish $runs runs in $minutes minutes: an input hangs it, or the runs are too many for the time (the inputs in flight are in the artifact)"
elif [[ -e "$cache/f/crash" ]]; then
	cp "$cache/f/crash" "$out/crash"
	echo "::error title=fuzz: $target::found a crash, failed check or leak (the input is the artifact's crash file; the log above has the trace)"
else
	echo "::error title=fuzz: $target::failed (exit $status) without a crashing input: see the log above"
fi
exit 1
