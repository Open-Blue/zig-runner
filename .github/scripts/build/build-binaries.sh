#!/usr/bin/env bash
# The release's binaries, stripped, with their debug info beside them.
#
#   build-binaries.sh <version> <out-dir>      e.g. build-binaries.sh v0.14.0 dist
set -euo pipefail
version=${1:?usage: build-binaries.sh VERSION OUT_DIR}
mkdir -p "${2:?usage: build-binaries.sh VERSION OUT_DIR}"
out=$(realpath "$2")
debug=${DEBUG_INFO:-}
scripts=$(realpath "$(dirname "$0")")
cd "$(dirname "$0")/../../../runner"
# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$out"
printf '%s' "$version" >"$scratch/version"

arches=(x86_64 aarch64)
pids=()
for arch in "${arches[@]}"; do
	zig_modules "$scratch" "$scratch/version" -OReleaseSafe -target "$arch-linux-musl"
	zig build-exe "${modules[@]}" --name runner -femit-bin="$scratch/full-$arch" &
	pids+=($!)
done
for pid in "${pids[@]}"; do wait "$pid"; done

files=()
for arch in "${arches[@]}"; do
	name=zig-runner-linux-$arch
	mkdir -p "$scratch/debug"
	"$scripts/split-debug.sh" "$scratch/full-$arch" "$out/$name" "$scratch/debug/$name.debug"
	files+=("$name")
	if [[ $debug == 1 ]]; then
		mv "$scratch/debug/$name.debug" "$out/$name.debug"
		files+=("$name.debug")
	fi
done
(cd "$out" && sha256sum "${files[@]}" >SHA256SUMS)
