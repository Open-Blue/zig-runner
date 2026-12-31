#!/usr/bin/env bash
# Fails for a file written as a string in Zig code that a program runs (.github/tools/inline_files.zig).
set -euo pipefail
cd "$(dirname "$0")/../../.."

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
zig test .github/tools/inline_files.zig -femit-bin="$scratch/test" 2>"$scratch/log" || {
	cat "$scratch/log" >&2
	exit 1
}
zig build-exe .github/tools/inline_files.zig -femit-bin="$scratch/inline_files"
git ls-files -z -- 'runner/*.zig' '.github/tools/*.zig' ':!runner/vendor' | xargs -0 "$scratch/inline_files"
