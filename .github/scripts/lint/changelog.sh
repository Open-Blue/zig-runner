#!/usr/bin/env bash
# The unreleased changelog entries: each has a known area and at most 200 characters (CONTRIBUTING.md, "Changelog").
set -euo pipefail
cd "$(dirname "$0")/../../.."

compgen -G '.changes/unreleased/*.yaml' >/dev/null || exit 0
notes=$(changie batch auto --dry-run)
areas=$(sed -n '/^components:/,/^componentFormat:/s/^    - /### /p' .changie.yaml)
if grep '^###' <<<"$notes" | grep -vxF "$areas"; then
	echo "::error::an entry's component is missing or not one of .changie.yaml's"
	exit 1
fi
if sed -E 's/ \(\[#[0-9]+\]\([^)]*\)\)$//' <<<"$notes" | grep -E '^\* .{201,}'; then
	echo "::error::an entry is over 200 characters"
	exit 1
fi
