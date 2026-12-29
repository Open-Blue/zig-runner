#!/usr/bin/env bash
# The pinned Zig, in the tool cache and on the next steps' PATH.
set -euo pipefail

version=0.17.0
arch=$(uname -m)
case $arch in
x86_64)
	sum=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
	tree_sum=310d0a4a95f328f94a350c4339226a4796daee589472b23f2a816d18874efaed
	;;
aarch64)
	sum=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
	tree_sum=aff98cd78f2569e83921f68c455fbfa81218d24718f8c24698f0ec10de4e9db8
	;;
*)
	echo "no Zig $version checksum for $arch" >&2
	exit 1
	;;
esac

dir="zig-$arch-linux-$version"
cache="${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/zig/$version"
tarball="$cache/$dir.tar.xz"
tree="$cache/$dir"
verified() { echo "$sum  ${1:-$tarball}" | sha256sum --check --quiet --status >/dev/null 2>&1; }
digest() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }

checked() { grep -qxF "$tree_sum $tree" <<<"${ZIG_RUNNER_TOOL_TREES:-}"; }
plain() { [ -z "$(find "$1" ! -type f ! -type d -print -quit 2>/dev/null)" ]; } # a link or a pipe would be in no digest

if checked && [ -d "$tree" ] && plain "$tree"; then
	echo "Zig $version: $tree is the tree zig-runner checked in Set up job"
elif [ ! -d "$tree" ] || ! plain "$tree" || [ "$(digest "$tree" 2>/dev/null)" != "$tree_sum" ]; then
	if verified; then
		echo "Zig $version: no usable tree in $cache; unpacking the tarball there, which matches its pinned checksum"
	else
		echo "Zig $version: no usable tree and no checked tarball in $cache; downloading $dir.tar.xz"
		mkdir -p "$cache"
		download=$(mktemp "$cache/.$dir.tar.xz.XXXXXX")
		fetched=""
		while read -r mirror; do
			if curl -fsSL --connect-timeout 10 --speed-limit 1048576 --speed-time 15 -o "$download" \
				"$mirror/$dir.tar.xz?source=zig-runner-install-zig" 2>/dev/null && verified "$download"; then
				fetched=$mirror
				break
			fi
			echo "Zig $version: the mirror $mirror gave no checked $dir.tar.xz (an error, under 1 MB/s for 15 s, or other bytes); trying the next"
		done < <(curl -fsSL --connect-timeout 10 -m 20 https://ziglang.org/download/community-mirrors.txt 2>/dev/null |
			grep -E '^https://[^[:space:]]+$' | shuf -n 3 || true)
		if [[ -n $fetched ]]; then
			echo "Zig $version: downloaded from the mirror $fetched"
		else
			curl -fsSL -o "$download" "https://ziglang.org/download/$version/$dir.tar.xz"
		fi
		if ! verified "$download"; then
			echo "Zig $version for $arch does not match its pinned checksum" >&2
			rm -f "$download"
			exit 1
		fi
		mv -f "$download" "$tarball" # whole or not at all: other jobs share the cache
	fi
	part=$(mktemp -d "$cache/.$dir.XXXXXX")
	tar -xJf "$tarball" -C "$part"
	if [ "$(digest "$part/$dir")" != "$tree_sum" ]; then
		echo "Zig $version for $arch unpacked to files that do not match their pinned digest" >&2
		rm -rf "$part"
		exit 1
	fi
	whole() { plain "$1" && [ "$(digest "$1")" = "$tree_sum" ]; }
	if ! mv -T "$part/$dir" "$tree" 2>/dev/null && ! whole "$tree"; then
		stale=$(mktemp -d "$cache/.stale.XXXXXX")
		mv -T "$tree" "$stale/tree" 2>/dev/null || true # moved, never removed in place: another job may be using it
		if ! mv -T "$part/$dir" "$tree" 2>/dev/null && ! whole "$tree"; then
			echo "Zig $version: could not put a whole tree at $tree" >&2
			rm -rf "$part"
			exit 1
		fi
		if [ ! -d "$stale/tree" ]; then
			rm -rf "$stale"
			echo "Zig $version: the bad tree was already gone (another job moved it); a whole tree is in place"
		elif whole "$stale/tree"; then
			echo "Zig $version: the tree moved aside was another job's whole one, kept in $stale (removed by a run a day later)"
		else
			rm -rf "$stale"
			echo "Zig $version: a tree whose files did not match their digest was replaced"
		fi
	fi
	rm -rf "$part"
fi
find "$cache" -mindepth 1 -maxdepth 1 \( -name '.stale.*' -o -name ".$dir.*" \) -mmin +1440 -exec rm -rf {} + 2>/dev/null || true

if [[ -n ${GITHUB_PATH:-} ]]; then
	echo "$tree" >>"$GITHUB_PATH"
else
	echo "Zig $version is in $tree; put it on your PATH: export PATH=\"$tree:\$PATH\""
fi
