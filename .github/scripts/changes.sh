#!/usr/bin/env bash
# Whether a change touches anything but docs: CI's "Changes" jobs (ci.yml, release.yml), whose
# output `code` the heavy jobs read (docs/CI.md, "Docs-only changes").
#
#   changes.sh BASE      the files changed between the commit BASE and HEAD
#   changes.sh --files   the files listed on standard input, NUL-separated (for trying the rule)
#
# Prints `code=true` or `code=false`, and appends it to $GITHUB_OUTPUT when that is set.
#
# Docs-only (`code=false`) is a change whose every file is Markdown under docs/ (docs/**/*.md), a
# top-level *.md (README.md, CONTRIBUTING.md, SECURITY.md...), or under .changes/ (changie's entries
# and versions). Anything else, and anything this cannot tell, is code: no file changed, a BASE that
# cannot be fetched, a git that fails. The checks that read those files run on every change anyway
# (the Workflows job's changie entries, security's Secrets), so they are not skipped by this.
#
# Renames are two paths (--no-renames): a file moved from runner/ into docs/ is a change to runner/.
set -euo pipefail
cd "$(dirname "$0")/../.."

result() {
	echo "code=$1"
	if [[ -n ${GITHUB_OUTPUT:-} ]]; then echo "code=$1" >>"$GITHUB_OUTPUT"; fi
	exit 0
}

# Every file docs-only, from a NUL-separated list on standard input; none at all is not.
classify() {
	local path n=0
	while IFS= read -r -d '' path; do
		n=$((n + 1))
		case $path in
		docs/*.md | .changes/*) ;;
		*/*) echo "changes: $path is code" >&2 && return 1 ;;
		*.md) ;;
		*) echo "changes: $path is code" >&2 && return 1 ;;
		esac
	done
	if ((n == 0)); then
		echo "changes: no file changed: run everything" >&2
		return 1
	fi
	echo "changes: $n files, all docs" >&2
}

case ${1:?usage: changes.sh BASE | changes.sh --files} in
--files)
	if classify; then result false; else result true; fi
	;;
*)
	base=$1
	if ! { git cat-file -e "$base^{commit}" 2>/dev/null ||
		git fetch -q --depth=1 --no-tags origin "$base"; }; then
		echo "::warning title=changes::could not fetch $base: running everything"
		result true
	fi
	# The diff to a file first, so a git that fails is told from an empty change.
	list=$(mktemp)
	trap 'rm -f "$list"' EXIT
	if ! git diff --name-only --no-renames -z "$base" HEAD >"$list"; then
		echo "::warning title=changes::git diff $base HEAD failed: running everything"
		result true
	fi
	if classify <"$list"; then result false; else result true; fi
	;;
esac
