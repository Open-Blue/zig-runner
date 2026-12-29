#!/usr/bin/env bash
# The network library's HTTP client (rust/zr-net/examples/netbench.rs) in several builds, run in
# turn against one TLS server on loopback (docs/BENCHMARKS.md, "The network library's build").
# Each VARIANT is NAME=SETTINGS: environment assignments for cargo
# (CARGO_PROFILE_RELEASE_OPT_LEVEL=3), `--features X`, and RUSTFLAGS_EXTRA=FLAG for one more rustc
# flag (no spaces). The first variant is the baseline the others are compared with, and its binary
# is also the server, so that only the client's build differs. Built as build-zr-net.sh builds the
# library: the pinned Rust, `zig cc`, the musl target, the release profile. Run by hand, before a
# change to how the library is built.
#
#   tools/netbench.sh ROUNDS RUNS VARIANT...
#   tools/netbench.sh 5 8 s= o3=CARGO_PROFILE_RELEASE_OPT_LEVEL=3
#
# Prints, per benchmark and build, the median round in ms (wall, and the client's CPU as NAME-cpu),
# its interquartile range, its fastest, and the median's change from the first variant.
set -euo pipefail
rounds=${1:?usage: netbench.sh ROUNDS RUNS VARIANT...}
runs=${2:?usage: netbench.sh ROUNDS RUNS VARIANT...}
shift 2
here=$(cd "$(dirname "$0")" && pwd)
scripts=$here/../../.github/scripts
# shellcheck source=.github/scripts/setup/install-rust.sh
. "$scripts/setup/install-rust.sh" >&2
# shellcheck source=.github/scripts/build/zig-cc-env.sh
. "$scripts/build/zig-cc-env.sh"
triple=$(uname -m)-unknown-linux-musl
zig_cc_env "$triple"
# An executable, which the library never is: `zig cc` brings musl's start files and libc itself,
# and Rust's own copies of them would be linked twice.
export "CARGO_TARGET_$(tr a-z- A-Z_ <<<"$triple")_RUSTFLAGS=-C link-self-contained=no"
cd "$here/../rust/zr-net"
scratch=$(mktemp -d)
server=
trap '[[ -n $server ]] && kill "$server"; rm -rf "$scratch"' EXIT

names=()
for v in "$@"; do
	name=${v%%=*}
	settings=()
	features=()
	read -ra words <<<"${v#*=}"
	for ((i = 0; i < ${#words[@]}; i++)); do
		if [[ ${words[i]} == RUSTFLAGS_EXTRA=* ]]; then
			settings+=("CARGO_TARGET_$(tr a-z- A-Z_ <<<"$triple")_RUSTFLAGS=-C link-self-contained=no ${words[i]#RUSTFLAGS_EXTRA=}")
		elif [[ ${words[i]} == --features ]]; then
			features=(--features "${words[i + 1]}")
			((i += 1))
		else
			settings+=("${words[i]}")
		fi
	done
	env "${settings[@]}" CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/../target}/netbench-$name" \
		cargo build --release --locked --example netbench --target "$triple" "${features[@]}" >&2
	cp "${CARGO_TARGET_DIR:-$PWD/../target}/netbench-$name/$triple/release/examples/netbench" "$scratch/$name"
	echo "netbench.sh: $name: $(stat -c %s "$scratch/$name") bytes" >&2
	names+=("$name")
done

"$scratch/${names[0]}" serve "$scratch/ca.pem" >"$scratch/port" &
server=$!
for _ in $(seq 100); do
	[[ -s $scratch/port ]] && break
	sleep 0.1
done
port=$(cat "$scratch/port")
for ((run = 0; run < runs; run++)); do
	for ((k = 0; k < ${#names[@]}; k++)); do
		name=${names[(run + k) % ${#names[@]}]}
		"$scratch/$name" client "$port" "$scratch/ca.pem" "$rounds" | sed "s/^/$name\t/" >>"$scratch/rounds.tsv"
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
