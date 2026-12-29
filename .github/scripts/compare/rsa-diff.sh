#!/usr/bin/env bash
# Compares the runner's RS256 signing (ring, through zr-net's zr_net_rs256_sign and
# runner/src/zr_net.zig's rs256Sign, for the JIT runner's and a GitHub App's JWTs) with Go's
# crypto/rsa SignPKCS1v15 on random keys and messages: runner/tools/rsadiff (Go) makes the keys
# and signs, runner/tools/rsacorpus.zig signs the same messages through the library call and prints
# every signature that is not the same byte for byte, and every key refused that should not be,
# with its key. Needs Go, and builds the network library (build-zr-net.sh, the pinned Rust).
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
