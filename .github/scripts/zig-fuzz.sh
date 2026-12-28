#!/usr/bin/env bash
# One fuzz target of runner/src/testing/fuzz.zig, for a bounded number of runs (fuzz-group.sh runs a list
# of them, for the analysis workflow):
#
#   zig-fuzz.sh TARGET RUNS MINUTES [OUT]
#
# TARGET is a test's name after "fuzz: " ("OCI layer"), RUNS what Zig's fuzzer takes (`100K`,
# `2M`), MINUTES the time it gets. Zig's fuzzer (`zig build test --fuzz=RUNS`) mutates the test's
# seed corpus, guided by coverage, and keeps what it found in runner/.zig-cache/f, which the
# workflow carries from one night to the next. Its instrumentation needs LLVM (`-Dllvm`): Zig's own
# x86_64 backend instruments nothing, and the run then fails on an empty coverage file.
#
# Every target is in the one test binary, and `-Dfuzz-target` says which of them runs, so only the
# first target on a machine waits for the compile (about 100 s): the next finds it in the cache.
#
# The fuzzer has no time limit of its own, and none per input, so RUNS is the bound and MINUTES
# catches an input that hangs the target: RUNS should take well under MINUTES. Outcomes:
#
#   exit 0  all RUNS done, no failure; the coverage report is printed
#   exit 1  a crash, a failed check or a leak: the input is copied to OUT/crash (Zig saves it as
#           .zig-cache/f/crash); a hang (MINUTES ran out): the inputs in flight (.zig-cache/f/in*)
#           are copied to OUT; or the build failed
#
# The first run of the workflow found a crash in hashFiles() that this script then called nothing
# found: Zig's own exit status says nothing about the test's, below.
#
# Each failure is a `::error` naming the target. A crash's input reproduces as a corpus entry of
# its test (`@embedFile` it into the test's `.corpus`), which `zig build test` then runs every time.
set -euo pipefail
cd "$(dirname "$0")/../../runner"

target=${1:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
runs=${2:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
minutes=${3:?usage: zig-fuzz.sh TARGET RUNS MINUTES [OUT]}
out=${4:-${RUNNER_TEMP:-/tmp}/fuzz}
mkdir -p "$out"
rm -f .zig-cache/f/crash .zig-cache/f/in*
# The coverage of the binary, which every target shares: without it the report of this target would
# start from the runs and the coverage of the ones before it.
rm -rf .zig-cache/v

# The fuzzer keeps a target's corpus under a hash of its test's name, which changed with fuzz.zig's
# move to src/testing/: the old one is renamed, once. To remove at v1.4.0, when every kept one has been.
if [[ -d .zig-cache/f ]]; then
	cat >"$out/dirs.zig" <<-'EOF'
		const std = @import("std");
		pub fn main(init: std.process.Init) !void {
		    var args = init.minimal.args.iterate();
		    _ = args.skip();
		    while (args.next()) |name| std.debug.print("{s} ", .{&std.fmt.hex(std.hash.Wyhash.hash(0, name))});
		    std.debug.print("\n", .{});
		}
	EOF
	read -r old new < <(zig run "$out/dirs.zig" -- "fuzz.test.fuzz: $target" "testing.fuzz.test.fuzz: $target" 2>&1)
	rm "$out/dirs.zig"
	[[ ! -d .zig-cache/f/$old || -d .zig-cache/f/$new ]] || mv ".zig-cache/f/$old" ".zig-cache/f/$new"
fi

# The packages first, tried three times: a failed lookup of github.com once failed a fuzz job
# that had nothing to do with its target ("NameServerFailure").
for attempt in 1 2 3; do
	zig build --fetch && break
	((attempt < 3)) || exit 1
	echo "::warning::fetching the packages failed (attempt $attempt of 3): trying again"
	sleep $((attempt * 15))
done

# The corpora on the machine as the run starts (this target's, and in a group its neighbours'): the fuzzer says nothing while it runs, so a run that ends at the
# time limit leaves this and its own timing as the facts to tell a slow target from a hang.
# (No directory on a first run: `find` fails, and pipefail with it.)
corpus_files=$({ find .zig-cache/f -type f 2>/dev/null || true; } | wc -l)
corpus_bytes=$({ find .zig-cache/f -type f -printf '%s\n' 2>/dev/null || true; } | awk '{ s += $1 } END { print s + 0 }')
echo "fuzz: $target: $runs runs asked, $minutes minutes allowed, from corpora of $corpus_files files, $corpus_bytes bytes"
started=$SECONDS

# The tests' output is only text to the job (zig-test.sh): an input can hold `::` lines.
stop="fuzz-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop"
status=0
# In chunks of a million runs, each a `zig build --fuzz` of its own on the corpus the last one kept
# (the runs add up: the report says "Runs: 20466 -> 1026029" for each), so that the job says how
# long each chunk took: the fuzzer itself says nothing until it finishes, and a target that gets
# dearer from night to night shows in the chunks of one night. The time limit is the whole run's.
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
	# GNU timeout signals the whole process group: the build runner and the test it runs.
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
	[[ -e .zig-cache/f/crash ]] && break
	grep -q '^error: ' "$out/chunk.log" && break
	remaining=$((remaining - n))
done
echo "::$stop::"
echo "fuzz: $target: $done_runs runs in $((SECONDS - started)) s (exit $status)"

# `zig build --fuzz=N` exits 0 even when the test failed (Zig 0.17 prints the failure, saves the
# input, and goes on to its report), so the crash file and the build runner's `error:` lines decide.
if ((status == 0)) && [[ ! -e .zig-cache/f/crash ]] && ! grep -q '^error: ' "$out/log"; then
	echo "fuzz: $target: $runs runs, nothing found"
	exit 0
fi
if ((status == 124 || status == 137)); then
	cp .zig-cache/f/in* "$out/" 2>/dev/null || true
	echo "::error title=fuzz: $target::did not finish $runs runs in $minutes minutes: an input hangs it, or the runs are too many for the time (the inputs in flight are in the artifact)"
elif [[ -e .zig-cache/f/crash ]]; then
	cp .zig-cache/f/crash "$out/crash"
	echo "::error title=fuzz: $target::found a crash, failed check or leak (the input is the artifact's crash file; the log above has the trace)"
else
	echo "::error title=fuzz: $target::failed (exit $status) without a crashing input: see the log above"
fi
exit 1
