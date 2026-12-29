#!/usr/bin/env bash
# Eviction on a disk that is really full: a small tmpfs.
#
#   full-disk-test.sh        from anywhere
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

if ! command -v bwrap >/dev/null || ! bwrap --ro-bind / / true 2>/dev/null; then
	[[ ${FULL_DISK_REQUIRED:-} == 1 ]] && { echo "::error::full-disk-test.sh: no bubblewrap, or no user namespaces" >&2 && exit 1; }
	echo "full-disk-test.sh: no bubblewrap, or no user namespaces: skipped" >&2
	exit 0
fi
scratch=$(mktemp -d)
trap 'rm -rf "${scratch:?}"' EXIT
git describe --tags --always --dirty --abbrev=8 >"$scratch/version"
# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh
zig_modules "$scratch" "$scratch/version"
zig test "${modules[@]}" --test-filter "really full" -femit-bin="$scratch/tests" --test-no-exec
require_tests "$scratch" "$scratch/tests" "really full"
bwrap --bind / / --dev /dev --proc /proc --size 67108864 --tmpfs /mnt \
	--setenv ZIG_RUNNER_FULL_DISK /mnt "$scratch/tests"
