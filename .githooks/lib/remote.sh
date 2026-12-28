# shellcheck shell=bash
# pre-push's checks on another host (CONTRIBUTING.md, "Git hooks"), for a machine whose own are
# slow or partial: a Mac runs them in a Linux VM, where the native backend's sandbox tests skip.
# Sourced by .githooks/pre-push when ZR_HOOKS_REMOTE is set, and nothing changes when it is not.
#
#   ZR_HOOKS_REMOTE=user@host        where the checks run (any destination ssh takes)
#   ZR_HOOKS_REMOTE_SSH="ssh -i KEY -J JUMP"
#                                    the ssh command (default: ssh)
#   ZR_HOOKS_REMOTE_DIR=DIR          the host's clone of the project (default: zig-runner-hooks, in
#                                    its home directory)
#   ZR_HOOKS_REMOTE_LOCK=FILE        a file the checks flock on the host, so they take turns with
#                                    its other heavy work (default: none)
#   ZR_HOOKS_REMOTE_PATH=DIRS        directories put first on the host's PATH (`:`-separated, `~`
#                                    its home): where its Zig, Rust and Docker are
#
# The commit goes as a git bundle of what main does not hold, over ssh's stdin; the host fetches
# main from the project's own URL first. The checks are the commit's own (.githooks of the commit
# being pushed, as CI's are), and the host needs what they need: git, Zig, Rust, Docker for the
# overlayfs run, Go only for lefthook (bash-runner.sh runs them without it). The push itself still
# goes from this machine, so the host needs no credentials of the project's.

# A word for a POSIX shell: single-quoted, with each ' closed, escaped and reopened.
remote_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

# remote_check SHA CHANGED_FILE HOOKS_DIR: the pre-push checks of SHA on $ZR_HOOKS_REMOTE, with
# HOOKS_DIR/lib/remote-checks.sh as the far side; their status.
remote_check() {
	local sha=$1 changed=$2 hooks=$3 url base bundle ref script args ssh status
	url=$(git remote get-url origin 2>/dev/null) || fail "ZR_HOOKS_REMOTE: this clone has no remote named origin to tell the host where to fetch main"
	case $url in
	git@github.com:*) url=https://github.com/${url#git@github.com:} ;;
	esac
	base=$(git merge-base "$sha" origin/main 2>/dev/null || echo "")
	bundle=$(mktemp -t zr-hooks-push.XXXXXX)
	# A ref of this push's own: worktrees share the clone's refs, and two may be pushed at once.
	ref=refs/zr-hooks/$sha.$$
	git update-ref "$ref" "$sha"
	# What main does not hold; the whole history only when the commit is main's already (a bundle
	# must carry something) or there is no main to leave out.
	if [[ -n $base && $base != "$sha" ]]; then
		git bundle create -q "$bundle" "$ref" "^$base" 2>/dev/null
	else
		git bundle create -q "$bundle" "$ref" 2>/dev/null
	fi
	status=$?
	git update-ref -d "$ref"
	((status == 0)) || {
		rm -f "$bundle"
		fail "ZR_HOOKS_REMOTE: could not bundle ${sha:0:8}"
	}
	script=$(base64 <"$hooks/lib/remote-checks.sh" | tr -d '\n')
	args=""
	for a in "${ZR_HOOKS_REMOTE_DIR:-zig-runner-hooks}" "$url" "$sha" "${ZR_HOOKS_REMOTE_LOCK:-}" \
		"${ZR_HOOKS_REMOTE_PATH:-}" "$(base64 <"$changed" | tr -d '\n')"; do
		args+=" $(remote_quote "$a")"
	done
	read -ra ssh <<<"${ZR_HOOKS_REMOTE_SSH:-ssh}"
	say "checking ${sha:0:8} on $ZR_HOOKS_REMOTE"
	# The verbose and exclude settings and what the change needs go along; nothing else of this machine's environment.
	"${ssh[@]}" "$ZR_HOOKS_REMOTE" \
		"env PRE_PUSH_VERBOSE=$(remote_quote "${PRE_PUSH_VERBOSE:-}") ZR_CODE=$(remote_quote "${ZR_CODE:-}") LEFTHOOK_EXCLUDE=$(remote_quote "${LEFTHOOK_EXCLUDE:-}") ZR_HOOKS=$(remote_quote "${ZR_HOOKS:-}") bash -c \"\$(printf %s $script | base64 -d)\" remote-checks.sh$args" <"$bundle"
	status=$?
	rm -f "$bundle"
	return "$status"
}
