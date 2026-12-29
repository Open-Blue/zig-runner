#!/usr/bin/env bash
# changes.sh BASE [HEAD]: whether a change touches anything but docs and comments (CONTRIBUTING.md, "How CI is organised").
set -euo pipefail
cd "$(dirname "$0")/../../.."

result() {
	echo "code=$1"
	if [[ -n ${GITHUB_OUTPUT:-} ]]; then echo "code=$1" >>"$GITHUB_OUTPUT"; fi
	exit 0
}

base=${1?usage: changes.sh BASE [HEAD]} head=${2:-HEAD}
[[ -n $base ]] || result true
if ! { git cat-file -e "$base^{commit}" 2>/dev/null ||
	git fetch -q --depth=1 --no-tags origin "$base"; }; then
	echo "::warning title=changes::could not fetch $base: running everything"
	result true
fi
list=$(mktemp)
trap 'rm -f "$list"' EXIT
if ! git diff --name-only --no-renames -z "$base" "$head" >"$list"; then
	echo "::warning title=changes::git diff $base $head failed: running everything"
	result true
fi
[[ -s $list ]] || {
	echo "changes: no file changed: run everything" >&2
	result true
}
while IFS= read -r -d '' path; do
	if [[ $path == docs/*.md || $path == docs/ontology/* || $path == .changes/* || $path == *.md && $path != */* ]]; then continue; fi
	if ! .github/scripts/ci/comment-only.py "$base" "$head" "$path"; then
		echo "changes: $path is code" >&2
		result true
	fi
done <"$list"
echo "changes: docs and comments only" >&2
result false
