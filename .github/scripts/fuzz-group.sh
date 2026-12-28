#!/usr/bin/env bash
# Several fuzz targets of runner/src/testing/fuzz.zig in one job (the analysis workflow's
# Fuzz), several at a time:
#
#   fuzz-group.sh OUT [RUNS] <LIST
#
# LIST has a target to a line, `TARGET = RUNS` ("YAML = 5M"); empty lines and lines starting with
# `#` are notes. RUNS, when given and not empty, replaces every line's own. Each target goes through
# zig-fuzz.sh with 50 minutes of its own, and leaves what it found in OUT/TARGET (its spaces as
# dashes). A target takes one core, so FUZZ_JOBS of them run at once: 3 on GitHub's four cores, 5 on a
# machine with 16 or more (which other jobs share). They start in the list's order: the longest
# first, so that none is left running alone at the end.
#
# One build serves them all: it is made first, and each of the FUZZ_JOBS slots gets a copy of the
# cache that holds it, as the fuzzer's files have fixed names there (zig-fuzz.sh). The corpora stay
# in runner/.zig-cache/f, linked into the slots.
#
# A target's output is printed when it ends, whole: `::stop-commands::` holds for a job's whole log,
# so two targets' lines cannot mix. A target that fails does not stop the others: the job fails at
# the end, with every failure named.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${1:?usage: fuzz-group.sh OUT [RUNS] <LIST}
override=${2:-}
jobs=${FUZZ_JOBS:-$(($(nproc) >= 16 ? 5 : 3))}
mkdir -p "$out"
out=$(cd "$out" && pwd)

targets=()
runs=()
while IFS= read -r line; do
	[[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
	if [[ ! $line =~ ^[[:space:]]*([^=]*[^=[:space:]])[[:space:]]*=[[:space:]]*([0-9]+[KkMm]?)[[:space:]]*$ ]]; then
		echo "::error::fuzz-group.sh: not \"TARGET = RUNS\": $line"
		exit 2
	fi
	targets+=("${BASH_REMATCH[1]}")
	runs+=("${override:-${BASH_REMATCH[2]}}")
done
if ((${#targets[@]} == 0)); then
	echo "::error::fuzz-group.sh: no target in the list"
	exit 2
fi

cache=$here/../../runner/.zig-cache
mkdir -p "$cache/f"
cache=$(cd "$cache" && pwd)
scratch=$(mktemp -d "$cache/../.fuzz-group.XXXXXX")
trap 'rm -rf "$scratch"' EXIT

# The build: a fuzzing one is made only by a run that fuzzes, so the first target's shortest. A crash
# in that run is not the group's end: the target finds it again below, and the others still run.
echo "::group::The build"
"$here/zig-fuzz.sh" "${targets[0]}" 1 30 "$scratch/build" || [[ -e $cache/f/crash ]] || exit 1
echo "::endgroup::"
for ((slot = 0; slot < jobs; slot++)); do
	mkdir -p "$scratch/$slot/tmp"
	# What was built (`o`) as links, a few hundred megabytes a slot otherwise: Zig replaces a file
	# there and never writes into it. The rest (the manifests) it does write into: copies.
	find "$cache" -mindepth 1 -maxdepth 1 ! -name f ! -name v ! -name tmp ! -name o -exec cp -a {} "$scratch/$slot/" \;
	cp -al "$cache/o" "$scratch/$slot/o"
done

# fuzz INDEX SLOT: one target, in the slot's cache.
fuzz() {
	local target=${targets[$1]} dir=$scratch/$2 started=$SECONDS result=ok corpus
	local at=$out/${target// /-}
	rm -rf "$dir/f"
	mkdir "$dir/f"
	for corpus in "$cache"/f/*/; do
		[[ -d $corpus ]] && ln -s "${corpus%/}" "$dir/f/"
	done
	mkdir -p "$at"
	ZIG_LOCAL_CACHE_DIR=$dir "$here/zig-fuzz.sh" "$target" "${runs[$1]}" 50 "$at" >"$scratch/$1.log" 2>&1 </dev/null || result=FAILED
	# A target's first corpus is a directory of the slot's: kept with the others.
	for corpus in "$dir"/f/*/; do
		[[ -d $corpus && ! -L ${corpus%/} ]] && mv "${corpus%/}" "$cache/f/"
	done
	printf '%-36s %6s runs %5d s  %s\n' "$target" "${runs[$1]}" $((SECONDS - started)) "$result" >"$scratch/$1.result"
}

declare -A slot_of=() index_of=()
free=()
for ((slot = 0; slot < jobs; slot++)); do free+=("$slot"); done
failed=()
next=0
while ((next < ${#targets[@]} || ${#index_of[@]} > 0)); do
	while ((next < ${#targets[@]} && ${#free[@]} > 0)); do
		slot=${free[0]}
		free=("${free[@]:1}")
		echo "fuzz: ${targets[$next]}: started"
		fuzz "$next" "$slot" &
		slot_of[$!]=$slot
		index_of[$!]=$next
		next=$((next + 1))
	done
	status=0
	wait -n -p ended "${!index_of[@]}" || status=$?
	index=${index_of[$ended]}
	free+=("${slot_of[$ended]}")
	unset "index_of[$ended]" "slot_of[$ended]"
	echo "::group::${targets[$index]}"
	cat "$scratch/$index.log"
	echo "::endgroup::"
	# No result: the slot itself failed (a full disk, say), which is not the target's pass.
	[[ -s $scratch/$index.result ]] || echo "${targets[$index]}: the slot failed (exit $status)  FAILED" >"$scratch/$index.result"
	cat "$scratch/$index.result"
	[[ $(<"$scratch/$index.result") == *"  ok" ]] || failed+=("${targets[$index]}")
done

printf '\n%s\n' "The group's targets:"
for ((index = 0; index < ${#targets[@]}; index++)); do cat "$scratch/$index.result"; done
if ((${#failed[@]} > 0)); then
	printf -v names '%s, ' "${failed[@]}"
	echo "::error title=fuzz::${#failed[@]} of ${#targets[@]} targets failed: ${names%, }"
	exit 1
fi
