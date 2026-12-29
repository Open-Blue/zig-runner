#!/usr/bin/env bash
# Proves that a Rust build uses nothing of the machine's C toolchain (docs/rust-net.md, "The build cache").
#
#   rust-image-free-check.sh [BASE]   with BASE, only if something the Rust build reads changed since
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if [[ -n ${1:-} ]]; then
	cd "$here/../../.."
	git cat-file -e "$1^{commit}" 2>/dev/null || git fetch -q --depth=1 --no-tags origin "$1"
	inputs=$(git diff --name-only "$1" HEAD -- runner/rust .github/actions/rust-cache .github/scripts/setup \
		.github/scripts/build/{build-zr-net,rust-image-free-check}.sh ':(glob).github/scripts/build/zig-*' .github/scripts/test/cargo-test.sh)
	[[ -n $inputs ]] || {
		echo "rust-image-free-check: no Rust build input changed since $1; not run"
		exit 0
	}
	echo "rust-image-free-check: Rust build inputs changed: ${inputs//$'\n'/, }"
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/shims"
for tool in cc gcc g++ c++ cpp clang clang++ ld ld.bfd ld.gold ld.lld ar ranlib nm objcopy strip as; do
	# shellcheck disable=SC2016 # $0 and $* are the shim's own, expanded when it runs
	printf '#!/bin/sh\necho "SHIM: the system tool %s was used: $0 $*" >&2\nexit 99\n' "$tool" >"$work/shims/$tool"
	chmod +x "$work/shims/$tool"
done
unset CC CXX AR LD CFLAGS RUSTFLAGS
export PATH="$work/shims:$PATH"
echo "rust-image-free-check.sh: cc is $(command -v cc), ar is $(command -v ar): both fail on use"
arch=$(uname -m)
for libc in musl gnu; do
	CARGO_TARGET_DIR=$work/target "$here/build-zr-net.sh" "$arch" "$work/$libc.a" "$libc"
	echo "rust-image-free-check.sh: $libc built with failing system tools: $(sha256sum "$work/$libc.a" | cut -c1-16)"
done
