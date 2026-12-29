#!/usr/bin/env bash
# How much a change grows the repository: lines added and removed, separately for the runner's code,
# tests, tooling, docs and vendored code (CONTRIBUTING.md, "Keeping it small"). For information
# only: CI's "Changes" job writes it to its summary, and nothing fails on it.
#
#   growth.sh BASE    what changed between the commit BASE and HEAD, as a Markdown table
#
# Zig and Rust keep unit tests in the file they test, so each such file is split in two before it is
# compared: its top-level `test` blocks (`mod tests` in Rust) count as tests, the rest as code. A
# file moved within its kind counts only the lines that changed in it; one moved from one kind to
# another counts as removed from the first and added to the second.
set -euo pipefail
cd "$(dirname "$0")/../../.."
base=${1:?usage: growth.sh BASE}

work=$(mktemp -d)
trap 'rm -rf "${work:?}"' EXIT

kind() {
	case $1 in
	runner/vendor/*) echo vendored ;;
	runner/src/testing/* | */testdata/* | */tests/*) echo tests ;;
	runner/src/* | runner/rust/*) echo code ;;
	*.md | docs/* | .changes/*) echo docs ;;
	*) echo tooling ;;
	esac
}

# The lines of a file that are in top-level test blocks (`-v want=1`), or that are not (`want=0`).
# shellcheck disable=SC2016 # awk's $0, not the shell's
split='/^test( |$)/ || /^mod tests \{/ { inside = 1 }
	inside + 0 == want { print }
	/^}/ || /^test .*}$/ { inside = 0 }'

# Copies PATH as it is in COMMIT to SIDE (a or b), under its kind.
place() {
	local commit=$1 side=$2 path=$3 to
	git cat-file -e "$commit:$path" 2>/dev/null || return 0
	to=$work/$side/$(kind "$path")/$path
	mkdir -p "$(dirname "$to")"
	git show "$commit:$path" >"$to"
	case $to in
	"$work/$side"/code/*.zig | "$work/$side"/code/*.rs)
		mkdir -p "$(dirname "$work/$side/tests/$path")"
		awk -v want=1 "$split" "$to" >"$work/$side/tests/$path"
		awk -v want=0 "$split" "$to" >"$to.code"
		mv "$to.code" "$to"
		;;
	esac
}

git diff --name-only --no-renames -z "$base" HEAD >"$work/paths"
while IFS= read -r -d '' path; do
	place "$base" a "$path"
	place HEAD b "$path"
done <"$work/paths"

echo "| | Added | Removed | Net |"
echo "| --- | ---: | ---: | ---: |"
for k in code tests tooling docs vendored; do
	mkdir -p "$work/a/$k" "$work/b/$k"
	# git diff ends with 1 when the two differ.
	stat=$(cd "$work" && git diff --no-index --shortstat -M "a/$k" "b/$k") || true
	added=$(grep -o '[0-9]* insertion' <<<"$stat" | cut -d' ' -f1) || added=0
	removed=$(grep -o '[0-9]* deletion' <<<"$stat" | cut -d' ' -f1) || removed=0
	case $k in code) name="The runner's code" ;; *) name=${k^} ;; esac
	printf '| %s | %d | %d | %+d |\n' "$name" "$added" "$removed" "$((added - removed))"
done
