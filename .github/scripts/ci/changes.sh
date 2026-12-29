#!/usr/bin/env bash
# Whether a change touches anything but docs and comments: CI's "Changes" jobs (test.yml, e2e.yml,
# release.yml), whose output `code` the heavy jobs read (docs/CI.md, "Docs-only changes"),
# and the pre-push hook.
#
#   changes.sh BASE [HEAD]    the files changed between the two commits; an empty BASE (a push) is code
#
# Prints `code=true` or `code=false`, and appends it to $GITHUB_OUTPUT when that is set.
#
# Docs-only (`code=false`) is a change whose every file is Markdown under docs/ (docs/**/*.md), a
# top-level *.md (README.md, CONTRIBUTING.md, SECURITY.md...), or under .changes/ (changie's entries
# and versions). A file whose comments alone changed counts too (comment-only.py). Anything else, and anything this cannot tell, is code: no file changed, a BASE that
# cannot be fetched, a git that fails. The checks that read those files run on every change anyway
# (the Workflows job's changie entries, security's Secrets), so they are not skipped by this.
#
# Renames are two paths (--no-renames): a file moved from runner/ into docs/ is a change to runner/.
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
# The diff to a file first, so a git that fails is told from an empty change.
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
	if [[ $path == docs/*.md || $path == .changes/* || $path == *.md && $path != */* ]]; then continue; fi
	if ! .github/scripts/ci/comment-only.py "$base" "$head" "$path"; then
		echo "changes: $path is code" >&2
		result true
	fi
done <"$list"
echo "changes: docs and comments only" >&2
result false
