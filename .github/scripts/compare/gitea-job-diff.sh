#!/usr/bin/env bash
# The job made from a Gitea or Forgejo task against Gitea's own workflow model.
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
zig build-exe -OReleaseSafe --dep runner -Mroot=tools/giteajobcorpus.zig -Mrunner=src/gitea_job_corpus.zig \
	--name giteajobcorpus -femit-bin="$scratch/giteajobcorpus" &
(cd tools/gitea-jobdiff && go run . -out "$scratch/answers.jsonl" ../../src/gitea/testdata/corpus)
wait
"$scratch/giteajobcorpus" src/gitea/testdata/corpus "$scratch/answers.jsonl"
