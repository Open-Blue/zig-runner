#!/usr/bin/env bash
# Checks every shell script's format; `-w` writes it.
set -euo pipefail
cd "$(dirname "$0")/../../.."

mode=-d
[[ ${1:-} == -w ]] && mode=-w

version=3.14.1
case "$(uname -s) $(uname -m)" in
"Linux x86_64") sum=76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf asset=shfmt_v${version}_linux_amd64 ;;
"Linux aarch64") sum=5f2db09dae91fca848f7adbdd014632e921a383863a2ad7e0450ad3aba0c6489 asset=shfmt_v${version}_linux_arm64 ;;
"Darwin x86_64") sum=d33eee0da0f92835b3562e9767a05cee7e4eaeef47daa03bfd09da17b4b590a6 asset=shfmt_v${version}_darwin_amd64 ;;
"Darwin arm64") sum=b7c872db63553ccffc7253aba3ed7d4885a27d83f1ba567b1138c6315a5847e5 asset=shfmt_v${version}_darwin_arm64 ;;
*)
	echo "no shfmt $version checksum for $(uname -s) $(uname -m)" >&2
	exit 1
	;;
esac

dir="${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/shfmt/$version"
bin="$dir/$asset"
verified() { [[ -f $bin && $(sha256sum <"$bin" | cut -d" " -f1) == "$sum" ]]; } # not --check: macOS's reads no list from stdin
if ! verified &>/dev/null; then
	mkdir -p "$dir"
	curl -fsSL -o "$bin.part" "https://github.com/mvdan/sh/releases/download/v$version/$asset"
	mv "$bin.part" "$bin"
	if ! verified; then
		echo "shfmt $version ($asset) does not match its pinned checksum" >&2
		rm -f "$bin"
		exit 1
	fi
fi
chmod +x "$bin"

mapfile -t scripts < <(
	git ls-files -z | xargs -0 grep -lsE '^#!/usr/bin/env (bash|sh)|^#!/bin/(ba)?sh|^# shellcheck shell=(ba)?sh' -- 2>/dev/null
)
if ! "$bin" "$mode" "${scripts[@]}"; then
	echo "shfmt: not formatted (the diff above); .github/scripts/lint/shfmt.sh -w formats them" >&2
	exit 1
fi
echo "shfmt: ${#scripts[@]} scripts formatted"
