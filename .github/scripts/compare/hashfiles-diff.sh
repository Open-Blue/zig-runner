#!/usr/bin/env bash
# hashfiles-diff.sh [cases] [seed]: hashFiles() against GitHub's, on awkward paths and random patterns.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

s=$(mktemp -d)
trap 'rm -rf "$s"' EXIT
zig build-exe --dep runner --dep corpus -Mroot=../.github/tools/hashfilescorpus.zig -Mrunner=src/hashfiles_corpus.zig -Mcorpus=../.github/tools/corpus.zig \
	--name hashfilescorpus -femit-bin="$s/hashfilescorpus" &
(cd ../.github/tools/hashfilesdiff && go run . -out "$s" -n "${1:-400}" -seed "${2:-1}")
wait

echo "== the reference: GitHub's hashFiles in node"
mkdir "$s/node"
cp ../.github/tools/hashfilesdiff/reference.mjs ../.github/tools/hashfilesdiff/package.json ../.github/tools/hashfilesdiff/package-lock.json "$s/node/"
docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$s/node:/app" -v "$s/tree:/tree:ro" \
	-v "$s/cases.json:/cases.json:ro" -w /app node:22-alpine@sha256:1314fb30ec37592d5845e5a160d522c0e680972aa534549940b8d73bde88481a sh -c 'npm ci --silent --ignore-scripts &&
		node reference.mjs /cases.json /tree' >"$s/reference.jsonl"

echo "== the runner's hashFiles against it"
"$s/hashfilescorpus" "$s/cases.json" /tree "$s" "$s/reference.jsonl"
