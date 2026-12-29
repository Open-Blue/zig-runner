#!/usr/bin/env bash
# RS256 signatures against Go's, byte for byte, on random keys and messages.
#
#   rsa-diff.sh [messages] [seed]     defaults: 2000, 1
set -euo pipefail
cd "$(dirname "$0")/../../../runner"
# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh

s=$(mktemp -d)
trap 'rm -rf "$s"' EXIT
zig_zr_net_args "$s" "$(uname -m)" musl
# shellcheck disable=SC2154 # set by zig_zr_net_args
zig build-exe -OReleaseSafe -target native-native-musl --dep zr_net --dep corpus -Mroot=tools/rsacorpus.zig \
	-Mzr_net=src/zr_net.zig -Mcorpus=tools/corpus.zig "${zr_net_args[@]}" --name rsacorpus -femit-bin="$s/rsacorpus" &
(cd tools/rsadiff && go run . -out "$s/cases.jsonl" -n "${1:-2000}" -seed "${2:-1}")
wait
"$s/rsacorpus" "$s/cases.jsonl"
