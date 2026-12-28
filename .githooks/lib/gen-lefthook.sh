#!/usr/bin/env bash
# Writes .githooks/lefthook.yml, lefthook's config, from .githooks/checks.sh: one job per check,
# which runs it through check.sh, and is skipped (check.sh --skip) when the change or the machine has
# no use for it. A group= is a piped group: one at a time, and the rest skipped after one fails.
#
#   .githooks/lib/gen-lefthook.sh            write it
#   .githooks/lib/gen-lefthook.sh --check    fail if it is not what checks.sh says (pre-push runs this)
#   .githooks/lib/gen-lefthook.sh --stdout   print it
set -euo pipefail
# shellcheck source=.githooks/lib/load.sh
. "$(dirname "$0")/load.sh"
out=$githooks/lefthook.yml

# A YAML double-quoted string.
yq() {
	local s=${1//\\/\\\\}
	printf '"%s"' "${s//\"/\\\"}"
}
# A shell single-quoted word.
shq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

# job HOOK I INDENT: check I as a job.
job() {
	local hook=$1 i=$2 p=$3 tags
	printf '%s- name: %s\n' "$p" "$(yq "${c_names[i]}")"
	if [[ -n ${c_tags[i]} ]]; then
		tags=${c_tags[i]}
		printf '%s  tags: [%s]\n' "$p" "${tags//,/, }"
	fi
	if [[ -n ${c_whens[i]} || ,${c_tags[i]}, == *,slow,* || ,${c_tags[i]}, == *,linux,* ]]; then
		printf '%s  skip:\n%s    - run: |-\n' "$p" "$p"
		# shellcheck disable=SC2016 # for the shell lefthook starts
		printf '%s        "${ZR_HOOKS_DIR:-.githooks}"/lib/check.sh --skip %s %s\n' "$p" "$hook" "$(shq "${c_names[i]}")"
	fi
	printf '%s  run: |-\n' "$p"
	# shellcheck disable=SC2016 # for the shell lefthook starts
	printf '%s    "${ZR_HOOKS_DIR:-.githooks}"/lib/check.sh %s %s\n' "$p" "$hook" "$(shq "${c_names[i]}")"
	[[ -z ${c_hints[i]} ]] || printf '%s  fail_text: %s\n' "$p" "$(yq "${c_hints[i]}")"
}

hook() {
	local hook=$1 i j done_groups=" "
	load_checks "$hook"
	printf "\n%s-checks:\n" "$hook"
	if $c_piped; then echo "  piped: true"; else echo "  parallel: true"; fi
	cat <<-'EOF'
		  # A rebase or a merge replays commits that were checked when they were made.
		  skip:
		    - merge
		    - rebase
		  jobs:
	EOF
	for i in "${!c_names[@]}"; do
		local g=${c_groups[i]}
		if [[ -z $g ]]; then
			job "$hook" "$i" "    "
			continue
		fi
		[[ $done_groups != *" $g "* ]] || continue
		done_groups+="$g "
		printf '    - name: %s\n      group:\n        piped: true\n        jobs:\n' "$(yq "$g, one at a time")"
		for j in "${!c_names[@]}"; do
			[[ ${c_groups[j]} != "$g" ]] || job "$hook" "$j" "          "
		done
	done
}

generate() {
	cat <<-'EOF'
		# Written by .githooks/lib/gen-lefthook.sh from .githooks/checks.sh: change that, then run this.
		#
		# lefthook (github.com/evilmartians/lefthook) runs the hooks' checks when Go is there to build it
		# (.githooks/lib/run-checks.sh), as .githooks/pre-push and pre-commit hand them over; it is not
		# installed as the hooks itself, and its hooks are named pre-push-checks and pre-commit-checks, not
		# git's, so it leaves working out the changed files to them. Each job runs one check through
		# .githooks/lib/check.sh.
		# CONTRIBUTING.md, "Git hooks".

		# A muted teal and a muted red of the same lightness (256-colour 66 and 131): red beside blue on a
		# dark background seems to sit apart (chromostereopsis), the brighter the more, and a brighter line
		# seems wider (irradiation). The plain bash runner draws the same.
		colors:
		  cyan: 66
		  red: 131
		  green: 71
		  yellow: 179
		  gray: 244

		output:
		  - meta
		  - summary
		  - success
		  - failure
		  - execution
		  - execution_out
		  - skips
	EOF
	hook pre-push
	hook pre-commit
}

case ${1:-} in
--stdout) generate ;;
--check)
	if ! diff -u "$out" <(generate); then
		echo "gen-lefthook.sh: .githooks/lefthook.yml is not what checks.sh says (above); .githooks/lib/gen-lefthook.sh writes it" >&2
		exit 1
	fi
	;;
"") generate >"$out" ;;
*)
	echo "usage: gen-lefthook.sh [--check|--stdout]" >&2
	exit 2
	;;
esac
