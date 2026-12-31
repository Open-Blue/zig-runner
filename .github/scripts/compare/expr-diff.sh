#!/usr/bin/env bash
# expr-diff.sh [count] [seed] [depth]: the expression evaluator against Gitea's, on random expressions.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
mkdir "$scratch/cases"
zig build-exe -OReleaseSafe --dep expr -Mroot=../.github/tools/exprcorpus.zig -Mexpr=src/expr.zig \
	--name exprcorpus -femit-bin="$scratch/exprcorpus" &
(cd ../.github/tools/exprdiff && go run . -n "${1:-20000}" -seed "${2:-1}" -depth "${3:-5}" \
	-out "$scratch/cases/generated.json")
wait
"$scratch/exprcorpus" "$scratch/cases"
