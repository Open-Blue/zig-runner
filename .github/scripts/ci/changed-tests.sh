#!/usr/bin/env bash
# The names of the tests that a change adds or edits, one a line.
#
#   changed-tests.sh BASE          the tests changed between the commit BASE and HEAD
#   changed-tests.sh BASE native   of those, the native backend's: what the pass as root runs
set -euo pipefail
cd "$(dirname "$0")/../../.."

base=${1:?usage: changed-tests.sh BASE [native]}
only=${2:-}
git cat-file -e "$base^{commit}" 2>/dev/null ||
	git fetch -q --depth=1 --no-tags origin "$base"

git diff -U0 -M --diff-filter=AMR "$base" HEAD -- 'runner/src/*.zig' |
	awk '
		/^\+\+\+ b\// { file = substr($0, 7); next }
		/^@@/ {
			split($3, range, ",")
			first = substr(range[1], 2) + 0
			count = (range[2] == "" ? 1 : range[2] + 0)
			if (count == 0) print file "\t" first "\t" first + 1
			else print file "\t" first "\t" first + count - 1
		}
	' |
	while IFS=$'\t' read -r file first last; do
		all=1
		[[ $only != native || $file == *native* ]] || all=0
		awk -v first="$first" -v last="$last" -v all="$all" '
			/^test "/ {
				name = $0
				sub(/^test "/, "", name)
				sub(/" *\{.*$/, "", name)
				start = NR
				inside = 1
				# `test "x" { ... }` on one line ends there.
				closing = ($0 ~ /\}[ \t]*$/)
			}
			inside && (closing || /^}/) {
				if (start <= last && NR >= first && name != "" && name !~ /[\\"]/ && (all || name ~ /native/)) print name
				inside = 0
				closing = 0
			}
		' "$file"
	done | sort -u
