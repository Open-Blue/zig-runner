# shellcheck shell=bash
# Reads .githooks/checks.sh: `load_checks HOOK` fills the arrays c_names, c_runs, c_hints and so on.
githooks=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

check() {
	local hook=$1 name=$2 kv run="" hint="" tags="" when="" group="" show="" needs=""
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
		needs=docker) needs=docker ;;
		*)
			echo "checks.sh: $hook \"$name\": no such key: ${kv%%=*} (run, hint, tags, when, group, show, needs=docker)" >&2
			exit 2
			;;
		esac
	done
	[[ -n $run ]] || {
		echo "checks.sh: $hook \"$name\" has no run=" >&2
		exit 2
	}
	c_names+=("$name") c_runs+=("$run") c_hints+=("$hint") c_tags+=("$tags")
	c_whens+=("$when") c_groups+=("$group") c_shows+=("$show") c_needs+=("$needs")
}

hook_piped() { [[ $1 != "$c_hook" ]] || c_piped=true; }

load_checks() {
	# shellcheck disable=SC2034 # read by those that source this
	c_hook=$1 c_piped=false
	c_names=() c_runs=() c_hints=() c_tags=() c_whens=() c_groups=() c_shows=() c_needs=()
	# shellcheck source=.githooks/checks.sh
	. "$githooks/checks.sh"
	((${#c_names[@]})) || {
		echo "checks.sh has no checks for $c_hook" >&2
		exit 2
	}
}

not_needed() {
	if [[ -n ${c_whens[$1]} ]] && ! grep -qE "${c_whens[$1]}" "$ZR_CHANGED"; then
		echo "no matching files"
	elif [[ ,${c_tags[$1]}, == *,linux,* && $(uname) != Linux ]]; then
		echo "needs Linux"
	elif [[ ${ZR_CODE:-} == code=false && ,${c_tags[$1]}, == *,slow,* ]]; then
		echo "only docs or comments changed"
	fi
}

docker_up() { command -v docker >/dev/null && docker info >/dev/null 2>&1; }

docker_wanted_by() {
	local i t
	for i in "${!c_names[@]}"; do
		[[ ${c_needs[i]} == docker && -z $(not_needed "$i") ]] || continue
		for t in ${c_tags[i]//,/ }; do [[ ,${LEFTHOOK_EXCLUDE:-}, != *",$t,"* ]] || continue 2; done
		echo "  - ${c_names[i]}"
	done
}

check_index() {
	local i
	for i in "${!c_names[@]}"; do
		[[ ${c_names[i]} != "$1" ]] || {
			echo "$i"
			return
		}
	done
}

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
