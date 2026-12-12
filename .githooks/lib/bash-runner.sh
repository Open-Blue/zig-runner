#!/usr/bin/env bash
# Runs a hook's checks (.githooks/checks.sh) with nothing but bash, where lefthook is not there:
# the same checks, run the same way (check.sh), shown as lefthook shows them. While they run, a
# live list: a spinner, a clock and the latest line of each running check. As each ends, its name
# beside a bar, teal when it passed and red, with its output, when it failed. Then a summary of
# every check ([✓] [✗] [-]) with its time, why one was skipped, and what to do about a failure.
#
#   .githooks/lib/bash-runner.sh HOOK [--tag TAG]... [--job NAME]...
#
# --tag and --job pick checks, as lefthook's do; LEFTHOOK_EXCLUDE=tag,... leaves some out (shown as
# skipped). A group= runs one check at a time, and the rest are skipped after one fails.
# run-checks.sh picks this runner or lefthook.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=.githooks/lib/load.sh
. "$here/load.sh"
hook=${1:?usage: bash-runner.sh HOOK [--tag TAG]... [--job NAME]...}
shift
tags_wanted=() jobs_wanted=()
while (($#)); do
	case $1 in
	--tag) tags_wanted+=("${2:?--tag needs a tag}") ;;
	--job) jobs_wanted+=("${2:?--job needs a name}") ;;
	*)
		echo "bash-runner.sh: --tag TAG or --job NAME, not $1" >&2
		exit 2
		;;
	esac
	shift 2
done
load_checks "$hook"
own_changed=""
if [[ -z ${ZR_CHANGED:-} ]]; then
	ZR_CHANGED=$(changed_by_hand)
	own_changed=$ZR_CHANGED
fi
export ZR_CHANGED

# has_tag "a,b" "a,c": whether the two lists share a tag.
has_tag() {
	local t
	for t in ${1//,/ }; do [[ ,$2, != *",$t,"* ]] || return 0; done
	return 1
}

# Which checks run: picked by --tag and --job (the others are not listed), and of those, skipped by
# LEFTHOOK_EXCLUDE's tags or a when= no changed file matches.
idx=() skipped=()
for i in "${!c_names[@]}"; do
	if ((${#tags_wanted[@]} + ${#jobs_wanted[@]})); then
		picked=false
		for t in "${tags_wanted[@]}"; do has_tag "$t" "${c_tags[i]}" && picked=true; done
		for j in "${jobs_wanted[@]}"; do [[ $j == "${c_names[i]}" || $j == "${c_groups[i]}" ]] && picked=true; done
		$picked || continue
	fi
	why=""
	if [[ -n ${LEFTHOOK_EXCLUDE:-} ]] && has_tag "${c_tags[i]}" "$LEFTHOOK_EXCLUDE"; then
		why="tags"
	elif [[ -n ${c_whens[i]} ]] && ! grep -qE "${c_whens[i]}" "$ZR_CHANGED"; then
		why="no matching files"
	fi
	idx+=("$i")
	skipped[i]=$why
done
((${#idx[@]})) || {
	echo "bash-runner.sh: no $hook check is picked by those --tag and --job" >&2
	exit 2
}

logs=$(mktemp -d -t "$hook-checks.XXXXXX")
now() { date +%s.%N; }
secs() { awk -v a="$1" -v b="$2" 'BEGIN{d=b-a; if (d<1) printf "%dms", d*1000; else printf "%.2fs", d}'; }
log_of() { printf '%s/%02d.log' "$logs" "$1"; }

# A unit runs its checks one after another, each into its own log, writing NN.began when one starts
# and NN.status ("CODE END") when it ends; after a failure the rest get "skip:REASON". A check of no
# group is a unit of its own; a group is one unit; a piped hook is one unit of them all.
run_unit() {
	local i failed=""
	for i; do
		if [[ -n $failed ]]; then
			echo "skip:after \"$failed\" failed" >"$logs/$i.status"
			continue
		fi
		now >"$logs/$i.began"
		"$here/check.sh" "$hook" "${c_names[i]}" >"$(log_of "$i")" 2>&1
		echo "$? $(now)" >"$logs/$i.tmp" && mv "$logs/$i.tmp" "$logs/$i.status"
		[[ $(cut -d' ' -f1 "$logs/$i.status") == 0 ]] || failed=${c_names[i]}
	done
}

start=$(now)
units=() # each a space-separated list of indices
declare -A group_unit=()
running=0
for i in "${idx[@]}"; do
	[[ -z ${skipped[i]} ]] || continue
	running=$((running + 1))
	g=${c_groups[i]}
	$c_piped && g="all"
	if [[ -z $g ]]; then
		units+=("$i")
	elif [[ -z ${group_unit[$g]:-} ]]; then
		group_unit[$g]=${#units[@]}
		units+=("$i")
	else
		k=${group_unit[$g]}
		units[k]+=" $i"
	fi
done
pids=()
for u in "${units[@]}"; do
	# shellcheck disable=SC2086 # a unit is a list of indices
	run_unit $u &
	pids+=($!)
done

dim=$'\033[2m' red=$'\033[31m' green=$'\033[32m' grey=$'\033[90m' off=$'\033[0m'
spin_c=$'\033[38;5;66m'
# The bar: ▎, a quarter block on the cell's left edge, which terminals draw themselves, to the pixel.
# A muted teal and a muted red of the same lightness (lefthook.yml's colours): red beside blue on a
# dark background seems to sit apart (chromostereopsis), the brighter the more, and a brighter line
# seems wider (irradiation).
bar=▎ bar_ok=$'\033[38;5;66m' bar_bad=$'\033[38;5;131m'
spin=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
tty=false
[[ -t 2 && ${TERM:-dumb} != dumb ]] && tty=true

declare -A status=() took=()
order=()
shown=0
clear_live() {
	((shown)) || return 0
	printf '\033[%dA' "$shown" >&2
	for ((k = 0; k < shown; k++)); do printf '\033[2K\n' >&2; done
	printf '\033[%dA' "$shown" >&2
	shown=0
}
# The live list: the checks running now, redrawn in place.
draw() {
	local i t last
	t=$(now)
	clear_live
	for i in "${idx[@]}"; do
		[[ -e $logs/$i.began && -z ${status[$i]:-} ]] || continue
		last=$(tail -n1 "$(log_of "$i")" 2>/dev/null | tr -d '\r' | cut -c1-60)
		printf '%s%s%s %-34s %s%8s  %s%s\n' "$spin_c" "${spin[tick % 10]}" "$off" "${c_names[i]}" "$dim" "$(secs "$(<"$logs/$i.began")" "$t")" "$last" "$off" >&2
		shown=$((shown + 1))
	done
}

printf '%s› %s%s · %d checks, %d skipped\n' "$dim" "$hook" "$off" "${#idx[@]}" "$((${#idx[@]} - running))" >&2
$tty && printf '\033[?25l' >&2
trap '$tty && printf "\033[?25h" >&2; rm -f "$own_changed"' EXIT
tick=0
while ((running > 0)); do
	$tty && draw
	sleep 0.1
	tick=$((tick + 1))
	for i in "${idx[@]}"; do
		[[ -z ${skipped[i]} && -z ${status[$i]:-} && -e $logs/$i.status ]] || continue
		line=$(<"$logs/$i.status")
		running=$((running - 1))
		$tty && clear_live
		if [[ $line == skip:* ]]; then
			status[$i]=skipped skipped[i]=${line#skip:}
			continue
		fi
		code=${line%% *} end=${line#* }
		status[$i]=$code took[$i]=$(secs "$(<"$logs/$i.began")" "$end")
		order+=("$i")
		if [[ $code == 0 ]]; then
			printf '%s%s%s %s %s❯%s\n' "$bar_ok" "$bar" "$off" "${c_names[i]}" "$dim" "$off" >&2
			sed "s/^/$bar_ok$bar$off   $dim/; s/\$/$off/" "$(log_of "$i")" >&2
		else
			# One unbroken bar: red down the failing check's output too.
			printf '%s%s%s %s%s ❯ exit status %s%s\n' "$bar_bad" "$bar" "$off" "$red" "${c_names[i]}" "$code" "$off" >&2
			sed "s/^/$bar_bad$bar$off   /" "$(log_of "$i")" >&2
		fi
	done
done
wait "${pids[@]}" 2>/dev/null

passed=0 failed=0 skips=0
for i in "${idx[@]}"; do
	case ${status[$i]:-skipped} in
	0) passed=$((passed + 1)) ;;
	skipped) skips=$((skips + 1)) ;;
	*) failed=$((failed + 1)) ;;
	esac
done
printf '%s────────────────────────────────────%s\n' "$grey" "$off" >&2
head=""
((failed)) && head+="${red}[✗] $failed failed${off} · "
((failed)) || head+="${green}[✓]${off} "
head+="${green}$passed passed${off}"
((skips)) && head+=" · ${grey}$skips skipped${off}"
printf '%s · %s%s%s\n' "$head" "$grey" "$(secs "$start" "$(now)")" "$off" >&2
for i in "${idx[@]}"; do
	[[ -z ${skipped[i]} ]] || printf '  %s[-] %-34s · %s%s\n' "$grey" "${c_names[i]}" "${skipped[i]}" "$off" >&2
done
for i in "${order[@]}"; do
	if [[ ${status[$i]} == 0 ]]; then
		printf '  %s[✓]%s %-34s %s· %s%s\n' "$green" "$off" "${c_names[i]}" "$grey" "${took[$i]}" "$off" >&2
	else
		printf '  %s[✗] %-34s%s %s· %s ·%s %s\n' "$red" "${c_names[i]}" "$off" "$grey" "${took[$i]}" "$off" "${c_hints[i]}" >&2
	fi
done
rm -rf "$logs"
((failed == 0))
