#!/usr/bin/env bash
# The far side of pre-push's ZR_HOOKS_REMOTE (CONTRIBUTING.md, "Git hooks"): run on the remote
# host as `bash -c` (the script itself sent base64 in the command, so stdin is free), with the
# commit to check arriving as a git bundle on stdin. It keeps a clone of
# the project in DIR, adds the commit to it from the bundle, checks it out in a worktree of its own,
# and runs that commit's own pre-push checks there, under LOCK when one is named (a host whose
# heavy work takes turns). The exit status is the checks'.
#
#   remote-checks.sh DIR URL SHA LOCK PATH_FIRST CHANGED_B64 < bundle
#
# DIR: the clone, relative to the home directory unless absolute. URL: where to clone it from the
# first time, and fetch main from (the bundle holds only what main does not). LOCK: a file to flock,
# or "". PATH_FIRST: directories to put first on PATH (`:`-separated, `~` the home), or "".
# CHANGED_B64: the changed paths, one per line, base64: the checks run by what changed.
set -uo pipefail
dir=$1 url=$2 sha=$3 lock=$4 path_first=$5 changed_b64=$6
say() { printf '\033[2mpre-push (remote %s): %s\033[0m\n' "$(hostname)" "$*" >&2; }

[[ $sha =~ ^[0-9a-f]{40}$ ]] || {
	echo "remote-checks.sh: not a commit: $sha" >&2
	exit 2
}
cd "$HOME" || exit 2
if [[ -n $path_first ]]; then PATH="${path_first//\~/$HOME}:$PATH"; fi
export PATH
# The build caches outlive each push's worktree, as pre-push's own do.
cache_root=${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-hooks
export ZIG_LOCAL_CACHE_DIR=${ZIG_LOCAL_CACHE_DIR:-$cache_root/zig-local}
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$cache_root/cargo-target}

work=$(mktemp -d -t zr-hooks-remote.XXXXXX) || exit 2
tree=$work/tree
cleanup() {
	git -C "$dir" worktree remove --force "$tree" >/dev/null 2>&1 || true
	rm -rf "$work"
}
trap cleanup EXIT
cat >"$work/push.bundle"
printf '%s' "$changed_b64" | base64 -d >"$work/changed" || exit 2

if [[ ! -d $dir/.git ]]; then
	say "cloning $url into $dir, once"
	git clone -q --filter=blob:none "$url" "$dir" || exit 2
fi
# The bundle's prerequisites are commits of main: fetched first, then the bundle on top.
git -C "$dir" fetch -q origin main || exit 2
# The commit is asked of the bundle by its hash, not read from FETCH_HEAD, which every push to this
# clone shares.
read -r held ref < <(git -C "$dir" bundle list-heads "$work/push.bundle")
[[ $held == "$sha" ]] || {
	echo "remote-checks.sh: the bundle holds ${held:-no commit}, not $sha" >&2
	exit 2
}
git -C "$dir" fetch -q --no-write-fetch-head "$work/push.bundle" "$ref" || {
	echo "remote-checks.sh: the bundle did not apply in $dir (is main there behind the push's base?)" >&2
	exit 2
}
git -C "$dir" worktree add --detach --quiet "$tree" "$sha" || exit 2

if [[ -n $lock ]]; then
	exec 9>>"$lock" || exit 2
	if ! flock -n 9; then
		say "waiting for $lock"
		flock 9 || exit 2
	fi
fi
say "checking ${sha:0:8} in $tree"
cd "$tree" || exit 2
ZR_CHANGED=$work/changed ZR_HOOKS_DIR="$tree/.githooks" "$tree/.githooks/lib/run-checks.sh" pre-push
