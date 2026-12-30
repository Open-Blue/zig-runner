# shellcheck shell=bash
# Runs pre-push's checks on another host over ssh (CONTRIBUTING.md, "Run the checks on another host").

remote_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

remote_unreachable() {
	printf '\033[31m%s:\033[0m ssh to %s failed, so there is no result: this is not a failed check (its error is above)\n' "${hook:?}" "$ZR_HOOKS_REMOTE" >&2
	cat >&2 <<-EOF
		  Run the checks on this machine:  env -u ZR_HOOKS_REMOTE git push
		  Stop using the other host:       unset ZR_HOOKS_REMOTE   (and remove it from where your shell or editor sets it)
		  Test the connection:             ${ZR_HOOKS_REMOTE_SSH:-ssh} $ZR_HOOKS_REMOTE true
	EOF
}

remote_check() {
	local sha=$1 changed=$2 hooks=$3 url base bundle ref script args ssh status
	url=$(git remote get-url origin 2>/dev/null) || fail "ZR_HOOKS_REMOTE: this clone has no remote named origin to tell the host where to fetch main"
	case $url in
	git@github.com:*) url=https://github.com/${url#git@github.com:} ;;
	esac
	base=$(git merge-base "$sha" origin/main 2>/dev/null || echo "")
	bundle=$(mktemp -t zr-hooks-push.XXXXXX)
	ref=refs/zr-hooks/$sha.$$
	git update-ref "$ref" "$sha"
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
	say "checking ${sha:0:8} on $ZR_HOOKS_REMOTE, because ZR_HOOKS_REMOTE is set"
	"${ssh[@]}" "$ZR_HOOKS_REMOTE" \
		"env PRE_PUSH_VERBOSE=$(remote_quote "${PRE_PUSH_VERBOSE:-}") ZR_CODE=$(remote_quote "${ZR_CODE:-}") LEFTHOOK_EXCLUDE=$(remote_quote "${LEFTHOOK_EXCLUDE:-}") ZR_HOOKS=$(remote_quote "${ZR_HOOKS:-}") bash -c \"\$(printf %s $script | base64 -d)\" remote-checks.sh$args" <"$bundle"
	status=$?
	rm -f "$bundle"
	((status != 255)) || remote_unreachable
	return "$status"
}
