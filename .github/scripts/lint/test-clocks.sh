#!/usr/bin/env bash
# No test in runner/src takes a slow machine for a broken one: a limit on how long something took is
# at least 30 s. Such a limit is there to tell a hang, or a wait of a minute and more, from an end,
# and costs nothing when the test passes; at 1 to 5 s it failed beside a build on the same machine.
# CI's "Workflows" job and the pre-push hook run this.
#
#   .github/scripts/lint/test-clocks.sh
#
# It reads the lines that hold a time (`took`, `elapsed`, `waited_ms`, a clock's `now` less a start)
# under a number of milliseconds. A counter of sleeps (`waited < 200`) has no unit to read, so that
# one is for the reviewer. Where a shorter limit is what the test is about, say why on its line, after
# `// clock-bound:`.
#
# To try it against a fixture: TEST_CLOCKS_ROOT replaces runner/src.
set -euo pipefail
cd "$(dirname "$0")/../../.."
root=${TEST_CLOCKS_ROOT:-runner/src}
least_ms=30000

# shellcheck disable=SC2016 # the $ are awk's, not the shell's
found=$(find "$root" -name '*.zig' -type f -print0 | sort -z | xargs -0 awk -v least="$least_ms" '
	/^[[:space:]]*\/\// || /clock-bound: ./ { next }
	!/expect\(|while \(/ { next }
	{
		rest = $0
		while (match(rest, /(took(_ms)?|elapsed(_ms)?|waited_ms|([nN]ow(Ms)?\([a-z_.]*\)|toMilliseconds\(\)) -%? [a-z_0-9.]+) <=? [0-9][0-9_]*[^0-9_]/)) {
			hit = substr(rest, RSTART, RLENGTH)
			after = substr(rest, RSTART + RLENGTH - 1)
			rest = substr(rest, RSTART + RLENGTH)
			number = hit
			sub(/.*<=? /, "", number)
			gsub(/[^0-9]/, "", number)
			# "300 * std.time.ms_per_s": seconds and minutes, not milliseconds.
			if (after ~ /^ \* std\.time\.ms_per_s/) number *= 1000
			if (after ~ /^ \* std\.time\.ms_per_min/) number *= 60000
			if (number + 0 < least) printf "%s:%d: %s\n", FILENAME, FNR, $0
		}
	}')
if [[ -n $found ]]; then
	while IFS= read -r line; do echo "::error::a test's limit under 30 s: $line"; done <<<"$found"
	echo "Give it 30 s or more, or test the outcome; where the short time is the point, say why after // clock-bound:"
	exit 1
fi
echo "test-clocks: no test limits a time to under 30 s"
