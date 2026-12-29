#!/usr/bin/env bash
# Formats what is staged, for the pre-commit, so a commit goes in formatted rather than refused:
#
#   .githooks/lib/fix-staged.sh zig|go|sh
#
# The staged files of that kind ($ZR_CHANGED lists them) are formatted as staged (git show :FILE),
# and the formatted content is staged in their place. A file staged whole is formatted in the
# working tree too. A file with edits not staged keeps them, unformatted and still unstaged: only
# its staged content changes, and it says so. Fails only when the formatter cannot read a file.
set -uo pipefail
kind=${1:?usage: fix-staged.sh zig|go|sh}
: "${ZR_CHANGED:?the pre-commit sets ZR_CHANGED, the staged files}"
cd "$(git rev-parse --show-toplevel)" || exit

case $kind in
zig) fmt=(zig fmt --stdin) ;;
go) fmt=(gofmt) ;;
sh)
	# The pinned shfmt .github/scripts/lint/shfmt.sh checks with, in its default style; that script
	# fetches and verifies it (whether the whole tree is formatted is not this script's to say).
	.github/scripts/lint/shfmt.sh >/dev/null 2>&1 || true
	version=$(sed -n 's/^version=//p' .github/scripts/lint/shfmt.sh)
	found=("${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/shfmt/$version"/shfmt_*)
	[[ -x ${found[0]} ]] || {
		echo "no shfmt $version (.github/scripts/lint/shfmt.sh fetches it)"
		exit 1
	}
	fmt=("${found[0]}")
	;;
*)
	echo "fix-staged.sh: zig, go or sh, not $kind" >&2
	exit 2
	;;
esac

# Whether the staged FILE is this kind's.
ours() {
	case $kind in
	zig) [[ $1 == *.zig || $1 == *.zon ]] && [[ $1 != runner/zig-pkg/* ]] ;;
	go) [[ $1 == *.go ]] ;;
	# As .github/scripts/lint/shellcheck.sh finds scripts: by their #! line, or `# shellcheck shell=`.
	sh) [[ $1 == *.sh ]] || git show ":$1" | grep -qsE '^#!/usr/bin/env (bash|sh)|^#!/bin/(ba)?sh|^# shellcheck shell=(ba)?sh' ;;
	esac
}

out=$(mktemp -t zr-fix.XXXXXX)
trap 'rm -f "$out"' EXIT
status=0
while IFS= read -r f; do
	if [[ -z $f ]] || ! git cat-file -e ":$f" 2>/dev/null || ! ours "$f"; then continue; fi
	if ! git show ":$f" | "${fmt[@]}" >"$out" 2>"$out.err"; then
		echo "$f: ${fmt[0]##*/} could not read it:"
		sed "s|<stdin>|$f|" "$out.err"
		status=1
		continue
	fi
	old=$(git rev-parse ":$f")
	new=$(git hash-object -w --stdin <"$out")
	[[ $new != "$old" ]] || continue
	mode=$(git ls-files --stage -- "$f" | cut -d' ' -f1)
	whole=false
	git diff --quiet -- "$f" && whole=true
	git update-index --cacheinfo "$mode,$new,$f"
	if $whole; then
		cat "$out" >"$f"
		echo "formatted $f"
	else
		echo "formatted $f as staged; its unstaged edits are left as they were, unformatted"
	fi
done <"$ZR_CHANGED"
rm -f "$out.err"
exit "$status"
