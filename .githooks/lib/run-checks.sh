#!/usr/bin/env bash
# Runs a hook's checks (.githooks/checks.sh), from the root of the tree being checked: with
# lefthook when Go is there to build it (once, pinned, into a cache), else with bash-runner.sh.
# Both run each check through check.sh and show the same; lefthook adds its own --tag, --job and
# lefthook-local.yml (CONTRIBUTING.md, "Git hooks").
#
#   .githooks/lib/run-checks.sh HOOK [--tag TAG]... [--job NAME]...
#
#   ZR_HOOKS=lefthook | bash   one runner, not the other (lefthook still needs Go the first time)
#   LEFTHOOK_EXCLUDE=slow,...  leave out the checks with those tags (either runner)
#
# The hooks set ZR_CHANGED (a file of the changed paths, one per line); by hand, without it, it is
# what this branch changed since it left main, and what is not committed yet.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
hook=${1:?usage: run-checks.sh HOOK [--tag TAG]... [--job NAME]...}
export ZR_HOOKS_DIR=${ZR_HOOKS_DIR:-$(dirname "$here")}

lefthook_version=v2.3.2
# lefthook's own source at that version, with one patch: its spinner shows how long each running
# check has taken, once it has taken 5 s (lefthook-elapsed.patch, to its internal/logger/spinner.go;
# lefthook has no such option). The cache is named by the patch too, so an edit to it builds anew.
patch=$here/lefthook-elapsed.patch
cache=${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-hooks/lefthook-$lefthook_version-$(git hash-object "$patch" | cut -c1-12)
say() { printf '\033[2m%s: %s\033[0m\n' "$hook" "$*" >&2; }

# The lefthook binary: built once into the cache, from the module Go downloads (checked against
# its checksum database, as `go install` checks it) with the patch applied. Nothing, and a note,
# when it cannot be.
lefthook_bin() {
	[[ -x $cache/lefthook ]] && echo "$cache/lefthook" && return
	command -v go >/dev/null || return 1
	say "building lefthook $lefthook_version, with the hooks' patch, once, into $cache (ZR_HOOKS=bash runs without it)"
	local src work ok=false
	src=$(go mod download -json "github.com/evilmartians/lefthook/v2@$lefthook_version" | sed -n 's/^[[:space:]]*"Dir": "\(.*\)",$/\1/p')
	work=$(mktemp -d -t zr-lefthook-src.XXXXXX)
	# The module cache is read-only: patched and built in a copy. `git apply` outside a repository
	# patches the directory it runs in; the ceiling keeps it from finding one above the copy.
	if [[ -n $src ]] && cp -R "$src/." "$work" && chmod -R u+w "$work" &&
		(cd "$work" && GIT_CEILING_DIRECTORIES=$(dirname "$work") git apply "$patch" && go build -trimpath -o "$cache/lefthook" .) >&2; then
		ok=true
	fi
	rm -rf "$work"
	$ok || {
		say "lefthook did not build; the checks run with bash instead"
		return 1
	}
	echo "$cache/lefthook"
}

runner=${ZR_HOOKS:-}
case $runner in
lefthook | bash | "") ;;
*)
	echo "run-checks.sh: ZR_HOOKS is lefthook or bash, not $runner" >&2
	exit 2
	;;
esac
bin=""
[[ $runner == bash ]] || bin=$(lefthook_bin) || bin=""
if [[ -z $bin ]]; then
	[[ $runner != lefthook ]] || {
		echo "run-checks.sh: ZR_HOOKS=lefthook, and lefthook is not built and Go is not there to build it" >&2
		exit 2
	}
	exec "$here/bash-runner.sh" "$@"
fi

own_changed=""
if [[ -z ${ZR_CHANGED:-} ]]; then
	# shellcheck source=.githooks/lib/load.sh
	. "$here/load.sh"
	ZR_CHANGED=$(changed_by_hand)
	own_changed=$ZR_CHANGED
fi
export ZR_CHANGED
shift
# The config written from checks.sh as it is now, so an edit to checks.sh runs before
# gen-lefthook.sh rewrites lefthook.yml. lefthook reads lefthook-local.yml beside it.
config=$(mktemp -d -t zr-lefthook.XXXXXX)
trap 'rm -rf "$config" "$own_changed"' EXIT
[[ ! -e $here/../../lefthook-local.yml ]] || cp "$here/../../lefthook-local.yml" "$config/"
[[ ! -e lefthook-local.yml ]] || cp lefthook-local.yml "$config/"
"$here/gen-lefthook.sh" --stdout >"$config/lefthook.yml"
LEFTHOOK_CONFIG=$config/lefthook.yml "$bin" run "$hook-checks" --no-auto-install "$@" </dev/null
