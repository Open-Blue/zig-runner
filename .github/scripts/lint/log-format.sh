#!/usr/bin/env bash
# The runner's own warnings and errors go through runner/src/logfmt.zig (`logfmt.warn(kind, ...)`,
# `logfmt.err`), so each has a kind an alert can key on (docs/OPERATIONS.md, "The runner's warnings
# and errors"). This fails on a `std.log.warn` or `std.log.err` anywhere else in runner/src, naming
# where; whole-line comments are left out. CI's "Workflows" job and the pre-push hook run this.
#
#   .github/scripts/lint/log-format.sh
set -euo pipefail
cd "$(dirname "$0")/../../.."

found=$(find runner/src -name '*.zig' -type f ! -path runner/src/logfmt.zig -print0 |
	xargs -0 grep -H -n -E 'std\.log\.(warn|err)\b' -- |
	grep -v -E '^[^:]+:[0-9]+:[[:space:]]*//' || true)
if [[ -n $found ]]; then
	echo "$found"
	echo "log-format: $(wc -l <<<"$found" | tr -d ' ') warning(s) or error(s) through std.log directly; use logfmt.warn(kind, ...) or logfmt.err (runner/src/logfmt.zig)" >&2
	exit 1
fi
echo "log-format: every warning and error in runner/src goes through logfmt"
