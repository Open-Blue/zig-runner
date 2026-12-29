#!/usr/bin/env bash
# A test's time limit is at least 30 s, or its line says why not after `// clock-bound:`.
#
#   test-clocks.sh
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
