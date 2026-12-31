#!/usr/bin/env bash
# hpack-diff.sh [connections] [seed]: the HPACK decoder against Go's, on random connections.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

s=$(mktemp -d)
trap 'rm -rf "$s"' EXIT
zig build-exe -OReleaseSafe --dep hpack --dep corpus -Mroot=../.github/tools/hpackcorpus.zig -Mhpack=src/hpack.zig -Mcorpus=../.github/tools/corpus.zig \
	--name hpackcorpus -femit-bin="$s/hpackcorpus" &
(cd ../.github/tools/hpackdiff && go run . -out "$s/cases.jsonl" -n "${1:-2000}" -seed "${2:-1}")
wait
"$s/hpackcorpus" "$s/cases.jsonl"
