# shellcheck shell=bash
# Runs pre-push's checks on another host over ssh (CONTRIBUTING.md, "Git hooks").
#
#   ZR_HOOKS_REMOTE=user@host    where the checks run
#   ZR_HOOKS_REMOTE_SSH=CMD      the ssh command (ssh)
#   ZR_HOOKS_REMOTE_DIR=DIR      the host's clone of the project (zig-runner-hooks)
#   ZR_HOOKS_REMOTE_LOCK=FILE    a lock shared with the host's other heavy work
#   ZR_HOOKS_REMOTE_PATH=DIRS    put first on the host's PATH

remote_quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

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
	say "checking ${sha:0:8} on $ZR_HOOKS_REMOTE"
	"${ssh[@]}" "$ZR_HOOKS_REMOTE" \
		"env PRE_PUSH_VERBOSE=$(remote_quote "${PRE_PUSH_VERBOSE:-}") ZR_CODE=$(remote_quote "${ZR_CODE:-}") LEFTHOOK_EXCLUDE=$(remote_quote "${LEFTHOOK_EXCLUDE:-}") ZR_HOOKS=$(remote_quote "${ZR_HOOKS:-}") bash -c \"\$(printf %s $script | base64 -d)\" remote-checks.sh$args" <"$bundle"
	status=$?
	rm -f "$bundle"
	return "$status"
}
