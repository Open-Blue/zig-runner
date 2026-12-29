#!/usr/bin/env bash
# The release's binaries, as `zig build -Doptimize=ReleaseSafe -Dtarget=... -Dversion=TAG` builds
# them, then stripped by split-debug.sh, but with the compiler directly (zig-modules.sh): on GitHub's
# runners, whose cache is always empty, `zig build` first spends about 100 s compiling Zig's build
# system. Both targets build at once. The binaries get the release's names, with SHA256SUMS beside
# them.
#
# Each is built with its debug info and stripped of it after (split-debug.sh), so that the debug
# info fits the binary. DEBUG_INFO=1 (the release, and its check on pull requests) keeps it,
# zig-runner-linux-ARCH.debug, in SHA256SUMS too: an address in a leak report or a panic of the
# binary resolves in it (docs/OPERATIONS.md, "Reading a leak report").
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
# The tag exactly, as `-Dversion` writes it.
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
	# The debug info has the release's name wherever it is made: the binary's link names it.
	mkdir -p "$scratch/debug"
	"$scripts/split-debug.sh" "$scratch/full-$arch" "$out/$name" "$scratch/debug/$name.debug"
	files+=("$name")
	if [[ $debug == 1 ]]; then
		mv "$scratch/debug/$name.debug" "$out/$name.debug"
		files+=("$name.debug")
	fi
done
(cd "$out" && sha256sum "${files[@]}" >SHA256SUMS)
