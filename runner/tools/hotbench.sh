#!/usr/bin/env bash
# The runner's hot paths in several builds, in turns (docs/BENCHMARKS.md, "CPU features").
#
#   tools/hotbench.sh ROUNDS RUNS VARIANT... [-- ARGS]    a VARIANT is NAME=FLAGS for zig build; the first is the baseline
#   tools/hotbench.sh 11 10 baseline= native=-Dcpu=native -- --zst L.tar.zst --gz L.tar.gz
set -euo pipefail
rounds=${1:?usage: hotbench.sh ROUNDS RUNS VARIANT... [-- ARGS]}
runs=${2:?usage: hotbench.sh ROUNDS RUNS VARIANT... [-- ARGS]}
shift 2
variants=()
while (($#)) && [[ $1 != -- ]]; do
	variants+=("$1")
	shift
done
(($#)) && shift
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

names=()
for v in "${variants[@]}"; do
	name=${v%%=*}
	read -ra flags <<<"${v#*=}"
	"${ZIG:-zig}" build hotbench -Doptimize=ReleaseSafe -Dstrip "${flags[@]}" --prefix "$scratch/$name"
	names+=("$name")
done
for ((run = 0; run < runs; run++)); do
	for ((k = 0; k < ${#names[@]}; k++)); do
		name=${names[(run + k) % ${#names[@]}]}
		"$scratch/$name/bin/hotbench" "$rounds" "$@" ../.github/workflows/test.yml ../.github/workflows/release.yml |
			grep -v '^#' | sed "s/^/$name\t/" >>"$scratch/rounds.tsv"
	done
done

printf '%-14s %-12s %10s %21s %10s %9s\n' benchmark build median "IQR" fastest change
for name in "${names[@]}"; do
	LC_ALL=C sort -t$'\t' -k2,2 -k3,3n <(awk -F'\t' -v n="$name" '$1 == n' "$scratch/rounds.tsv")
done | awk -F'\t' -v first="${names[0]}" '
	function flush() {
		if (n == 0) return
		med = (n % 2) ? t[(n + 1) / 2] : (t[n / 2] + t[n / 2 + 1]) / 2
		q1 = t[int((n + 3) / 4)]; q3 = t[int((3 * n + 1) / 4)]
		key = bench
		if (build == first) { base[key] = med; change = "" } else { change = sprintf("%+.2f%%", (med / base[key] - 1) * 100) }
		line[key] = line[key] sprintf("%-14s %-12s %10.3f %10.3f-%-10.3f %10.3f %9s\n", bench, build, med / 1e6, q1 / 1e6, q3 / 1e6, t[1] / 1e6, change)
		if (!(key in seen)) { seen[key] = 1; order[++k] = key }
		n = 0
	}
	$1 != build || $2 != bench { flush(); build = $1; bench = $2 }
	{ t[++n] = $3 }
	END { flush(); for (i = 1; i <= k; i++) printf "%s", line[order[i]] }'
