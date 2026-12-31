#!/usr/bin/env bash
# changes.sh BASE [HEAD]: whether a change touches code, and native code (CONTRIBUTING.md, "How CI is organised").
set -euo pipefail
cd "$(dirname "$0")/../../.."

result() {
	echo "code=$1"
	if [[ -n ${GITHUB_OUTPUT:-} ]]; then printf 'code=%s\nnative=%s\n' "$1" "${2:-$1}" >>"$GITHUB_OUTPUT"; fi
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
code=false
while IFS= read -r -d '' path; do
	if [[ $code == true && $path != runner/src/native/* ]]; then continue; fi
	if [[ $path == docs/*.md || $path == .changes/* || $path == *.md && $path != */* ]]; then continue; fi
	if ! .github/scripts/ci/comment-only.py "$base" "$head" "$path"; then
		echo "changes: $path is code" >&2
		code=true
		if [[ $path == runner/src/native/* ]]; then result true; fi
	fi
done <"$list"
if [[ $code == true ]]; then result true false; fi
echo "changes: docs and comments only" >&2
result false
