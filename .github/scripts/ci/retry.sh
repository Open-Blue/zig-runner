#!/usr/bin/env bash
# Runs a command up to three times while it exits with STATUS (a failed request, not a finding).
#
#   retry.sh STATUS COMMAND...
set -euo pipefail

again=${1:?} status=0
shift
for attempt in 1 2 3; do
	status=0
	"$@" || status=$?
	((status == again && attempt < 3)) || exit "$status"
	echo "::warning::$(basename "$1") could not reach its server (attempt $attempt of 3): trying again"
	sleep $((attempt * 15))
done
