#!/usr/bin/env bash
# Lints every shell script, found by its first line.
set -euo pipefail
cd "$(dirname "$0")/../../.."

mapfile -t scripts < <(
	git ls-files -z | xargs -0 grep -lsE '^#!/usr/bin/env (bash|sh)|^#!/bin/(ba)?sh|^# shellcheck shell=(ba)?sh' -- 2>/dev/null
)
docker run --rm -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d -x "${scripts[@]}"
echo "shellcheck: ${#scripts[@]} scripts, no findings"
