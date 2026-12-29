#!/usr/bin/env bash
# The far side of ZR_HOOKS_REMOTE: checks a commit that arrives as a git bundle on stdin.
#
#   remote-checks.sh DIR URL SHA LOCK PATH_FIRST CHANGED_B64 < bundle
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
git -C "$dir" fetch -q origin main || exit 2
read -r held ref < <(git -C "$dir" bundle list-heads "$work/push.bundle") # not FETCH_HEAD: every push to this clone shares it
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
