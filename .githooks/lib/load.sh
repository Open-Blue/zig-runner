# shellcheck shell=bash
# Reads .githooks/checks.sh: `load_checks HOOK` fills, for that hook's checks in the order listed,
# the arrays c_names, c_runs, c_hints, c_tags, c_whens, c_groups and c_shows, and sets c_piped when
# the hook's checks run one at a time. Sourced by check.sh, gen-lefthook.sh and bash-runner.sh.
githooks=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

check() {
	local hook=$1 name=$2 kv run="" hint="" tags="" when="" group="" show=""
	shift 2
	[[ $hook == "$c_hook" ]] || return 0
	for kv; do
		case $kv in
		run=*) run=${kv#run=} ;;
		hint=*) hint=${kv#hint=} ;;
		tags=*) tags=${kv#tags=} ;;
		when=*) when=${kv#when=} ;;
		group=*) group=${kv#group=} ;;
		show=*) show=${kv#show=} ;;
		*)
			echo "checks.sh: $hook \"$name\": no such key: ${kv%%=*} (run, hint, tags, when, group, show)" >&2
			exit 2
			;;
		esac
	done
	[[ -n $run ]] || {
		echo "checks.sh: $hook \"$name\" has no run=" >&2
		exit 2
	}
	c_names+=("$name") c_runs+=("$run") c_hints+=("$hint") c_tags+=("$tags")
	c_whens+=("$when") c_groups+=("$group") c_shows+=("$show")
}

hook_piped() { [[ $1 != "$c_hook" ]] || c_piped=true; }

load_checks() {
	# shellcheck disable=SC2034 # read by those that source this
	c_hook=$1 c_piped=false
	c_names=() c_runs=() c_hints=() c_tags=() c_whens=() c_groups=() c_shows=()
	# shellcheck source=.githooks/checks.sh
	. "$githooks/checks.sh"
	((${#c_names[@]})) || {
		echo "checks.sh has no checks for $c_hook" >&2
		exit 2
	}
}

# Why the check at index $1 is not needed for this change, or nothing. The pre-push hook sets
# ZR_CODE to what changes.sh prints: code=false when only docs or comments changed.
not_needed() {
	if [[ -n ${c_whens[$1]} ]] && ! grep -qE "${c_whens[$1]}" "$ZR_CHANGED"; then
		echo "no matching files"
	elif [[ ,${c_tags[$1]}, == *,linux,* && $(uname) != Linux ]]; then
		echo "needs Linux"
	elif [[ ${ZR_CODE:-} == code=false && ,${c_tags[$1]}, == *,slow,* ]]; then
		echo "only docs or comments changed"
	fi
}

# The index of the check NAME, or nothing.
check_index() {
	local i
	for i in "${!c_names[@]}"; do
		[[ ${c_names[i]} != "$1" ]] || {
			echo "$i"
			return
		}
	done
}

# The files a check looks at when it is run by hand, not by a hook: what this branch changed since
# it left main, and what is not committed yet. ZR_CHANGED names a file of them, one per line.
changed_by_hand() {
	local base list
	list=$(mktemp -t zr-changed.XXXXXX)
	base=$(git merge-base HEAD origin/main 2>/dev/null) || base=HEAD
	{
		git diff --name-only "$base" HEAD
		git diff --name-only HEAD
		git ls-files --others --exclude-standard
	} | sort -u >"$list"
	echo "$list"
}
