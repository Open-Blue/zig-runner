#!/usr/bin/env bash
# Formats what is staged.
#
#   fix-staged.sh zig|go|sh
set -uo pipefail
kind=${1:?usage: fix-staged.sh zig|go|sh}
: "${ZR_CHANGED:?the pre-commit sets ZR_CHANGED, the staged files}"
cd "$(git rev-parse --show-toplevel)" || exit

case $kind in
zig) fmt=(zig fmt --stdin) ;;
go) fmt=(gofmt) ;;
sh)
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

ours() { # FILE: whether it is this kind's
	case $kind in
	zig) [[ $1 == *.zig || $1 == *.zon ]] && [[ $1 != runner/zig-pkg/* ]] ;;
	go) [[ $1 == *.go ]] ;;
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
