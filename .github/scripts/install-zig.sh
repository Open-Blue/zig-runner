#!/usr/bin/env bash
# Installs Zig for this job and puts it on the job's PATH. The download is checked against the
# checksum ziglang.org publishes (https://ziglang.org/download/index.json), pinned here, so a
# changed or replaced tarball fails the job instead of building the release. A new Zig version
# means new checksums from that index, the same version in runner/build.zig.zon, and a new
# RUNNER_ZIG_SEED for runners that seed Zig caches (deploy/runner.env.example).
#
# Zig is unpacked into RUNNER_TOOL_CACHE, which a self-hosted runner keeps between jobs, and the
# unpacked tree is checked against a digest of all its files, pinned here too: a tree that another
# job changed is unpacked afresh, never used. On a Raspberry Pi, unpacking costs 9-16 s in a job
# and writes 588 MB to its disk; the check costs 2-10 s, depending on how much of the tree the page
# cache still holds, and writes nothing. The tree's digest is
#
#   find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum
#
# run inside the tree unpacked from the checked tarball.
#
# zig-runner computes the same digest of every tree in the tool cache in "Set up job", before any
# step of the job can write there, from lists no step can reach (runner/src/native/tool_trees.zig),
# and passes each tree's path and digest in ZIG_RUNNER_TOOL_TREES. When it names this tree with the
# pinned digest, the tree is the one checked and this script does not read it again (0.7-1 s on
# the laptop, 10-19 s on razorbill under load). Anything else, the variable unset on GitHub's
# runners included, means the check here. Either way a tree with an entry that is not a file or a
# directory is not used (`plain`).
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
# Silent either way: with no tarball in the cache yet (the usual case on a GitHub-hosted runner),
# sha256sum --status still prints "FAILED open or read", which reads like a failed check.
verified() { echo "$sum  ${1:-$tarball}" | sha256sum --check --quiet --status >/dev/null 2>&1; }
digest() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }

checked() { grep -qxF "$tree_sum $tree" <<<"${ZIG_RUNNER_TOOL_TREES:-}"; }
# The digest is of regular files only, so a link, a pipe or a device in the tree is in no digest,
# and a job that planted one beside the files (zig -> a tool of its own) would have it on PATH
# with the pinned digest still matching. Zig's tarballs hold none (checked for x86_64 and aarch64
# at 0.17.0): a tree with one is not the tree, whoever says it was checked.
plain() { [ -z "$(find "$1" ! -type f ! -type d -print -quit 2>/dev/null)" ]; }

if checked && [ -d "$tree" ] && plain "$tree"; then
	echo "Zig $version: $tree is the tree zig-runner checked in Set up job"
elif [ ! -d "$tree" ] || ! plain "$tree" || [ "$(digest "$tree" 2>/dev/null)" != "$tree_sum" ]; then
	if verified; then
		echo "Zig $version: no usable tree in $cache; unpacking the tarball there, which matches its pinned checksum"
	else
		echo "Zig $version: no usable tree and no checked tarball in $cache; downloading $dir.tar.xz"
		mkdir -p "$cache"
		# Into a file of this job's own, checked, and only then renamed into place: jobs that share
		# the tool cache and start cold together (a new Zig version on a self-hosted pool) each
		# download, and with one name for the download the first job's rename took the file from
		# under the second ("mv: cannot stat ....tar.xz.part", 2026-11-20), and the second's curl
		# rewrote the tarball the first was checking. The rename is atomic, so the tarball at its
		# name is always whole and checked; a later job's rename replaces it with the same bytes.
		download=$(mktemp "$cache/.$dir.tar.xz.XXXXXX")
		# From Zig's community mirrors first, as ziglang.org asks of CI, and ziglang.org itself
		# last. ziglang.org alone was the merge queue's slowest step: the e2e suite's tool cache
		# job, which downloads on a fresh runner every time, took 15-24 s, but 192 s and 229 s on
		# 2026-12-21 and 2026-12-26, which left the suite's later reruns no time (e2e/cache,
		# attempt 3: not done within the suite's 300 s). Any mirror's bytes are checked against the
		# same pinned checksum, so a mirror can only be slow or wrong, never trusted: a transfer
		# under 1 MB/s for 15 s, an error or bytes that do not match move on to the next one.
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
		mv -f "$download" "$tarball"
	fi
	# Unpacked beside the tree and moved into place whole, so a job running at the same time never
	# sees half a tree.
	part=$(mktemp -d "$cache/.$dir.XXXXXX")
	tar -xJf "$tarball" -C "$part"
	if [ "$(digest "$part/$dir")" != "$tree_sum" ]; then
		echo "Zig $version for $arch unpacked to files that do not match their pinned digest" >&2
		rm -rf "$part"
		exit 1
	fi
	# Into place whole, and no tree is ever removed where it stands: another job may be checking or
	# using it (three jobs installing at once removed each other's trees mid-check, 2026-11-20).
	# The rename works when no tree is there; a tree that is there and whole is another job's,
	# finished first, and is used as it is; a bad one is renamed aside first, then removed.
	# What was moved aside is removed only if it is not whole: when two jobs repair a bad tree at
	# once, the second moves aside the first's good tree, which the first may be running (the same
	# window install-rust.sh closed, 2026-12-05).
	whole() { plain "$1" && [ "$(digest "$1")" = "$tree_sum" ]; }
	if ! mv -T "$part/$dir" "$tree" 2>/dev/null && ! whole "$tree"; then
		stale=$(mktemp -d "$cache/.stale.XXXXXX")
		mv -T "$tree" "$stale/tree" 2>/dev/null || true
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
# Kept trees and the work of killed jobs, beside the tree under dot names (no digest walks them),
# once no job can still be running them: a day is longer than any job's limit.
find "$cache" -mindepth 1 -maxdepth 1 \( -name '.stale.*' -o -name ".$dir.*" \) -mmin +1440 -exec rm -rf {} + 2>/dev/null || true

# In a workflow step, the next steps' PATH. Run by hand (the README's quick start), there is no
# GITHUB_PATH: say where Zig is instead of failing on the unset variable after installing it.
if [[ -n ${GITHUB_PATH:-} ]]; then
	echo "$tree" >>"$GITHUB_PATH"
else
	echo "Zig $version is in $tree; put it on your PATH: export PATH=\"$tree:\$PATH\""
fi
