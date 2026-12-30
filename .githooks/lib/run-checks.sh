#!/usr/bin/env bash
# run-checks.sh HOOK [--tag TAG]... [--job NAME]...: runs a hook's checks: with lefthook where Go can build it, else with bash-runner.sh.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
hook=${1:?usage: run-checks.sh HOOK [--tag TAG]... [--job NAME]...}
export ZR_HOOKS_DIR=${ZR_HOOKS_DIR:-$(dirname "$here")}

if (($# == 1)) && [[ -n ${ZR_CHANGED:-} ]]; then
	# shellcheck source=.githooks/lib/load.sh
	. "$here/load.sh"
	load_checks "$hook"
	wanted=$(docker_wanted_by)
	[[ -z $wanted ]] || docker_up || {
		printf '\033[31m%s:\033[0m Docker is not running on %s, and these checks need it:\n%s\n' "$hook" "$(hostname)" "$wanted" >&2
		echo "Start Docker there, and check that \`docker info\` answers. No check was run." >&2
		exit 3
	}
fi

lefthook_version=v2.3.2
patch=$here/lefthook-elapsed.patch
cache=${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-hooks/lefthook-$lefthook_version-$(git hash-object "$patch" | cut -c1-12)
say() { printf '\033[2m%s: %s\033[0m\n' "$hook" "$*" >&2; }

lefthook_bin() {
	[[ -x $cache/lefthook ]] && echo "$cache/lefthook" && return
	command -v go >/dev/null || return 1
	say "building lefthook $lefthook_version, with the hooks' patch, once, into $cache (ZR_HOOKS=bash runs without it)"
	local src work ok=false
	src=$(go mod download -json "github.com/evilmartians/lefthook/v2@$lefthook_version" | sed -n 's/^[[:space:]]*"Dir": "\(.*\)",$/\1/p')
	work=$(mktemp -d -t zr-lefthook-src.XXXXXX)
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
config=$(mktemp -d -t zr-lefthook.XXXXXX)
trap 'rm -rf "$config" "$own_changed"' EXIT
[[ ! -e $here/../../lefthook-local.yml ]] || cp "$here/../../lefthook-local.yml" "$config/"
[[ ! -e lefthook-local.yml ]] || cp lefthook-local.yml "$config/"
"$here/gen-lefthook.sh" --stdout >"$config/lefthook.yml"
LEFTHOOK_CONFIG=$config/lefthook.yml "$bin" run "$hook-checks" --no-auto-install "$@" </dev/null
