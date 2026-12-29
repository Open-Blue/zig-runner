#!/usr/bin/env bash
# The HPACK decoder against Go's, on random connections.
#
#   hpack-diff.sh [connections] [seed]     defaults: 2000, 1
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

s=$(mktemp -d)
trap 'rm -rf "$s"' EXIT
zig build-exe -OReleaseSafe --dep hpack --dep corpus -Mroot=tools/hpackcorpus.zig -Mhpack=src/hpack.zig -Mcorpus=tools/corpus.zig \
	--name hpackcorpus -femit-bin="$s/hpackcorpus" &
(cd tools/hpackdiff && go run . -out "$s/cases.jsonl" -n "${1:-2000}" -seed "${2:-1}")
wait
"$s/hpackcorpus" "$s/cases.jsonl"
