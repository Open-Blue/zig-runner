#!/usr/bin/env bash
# Every path that a workflow's `paths:`, a hook or .github/outside-paths names is a file that exists.
set -euo pipefail
cd "${1:-$(dirname "$0")/../../..}"

status=0
count=0
while IFS=: read -r file line path; do
	count=$((count + 1))
	if [[ -z $(git ls-files -- ":(glob)${path#!}" | head -n1) ]]; then
		echo "::error file=$file,line=$line::$path matches no tracked file: correct it, or the workflow never runs for it"
		status=1
	fi
done < <(awk '
	/^[[:space:]]*paths(-ignore)?:[[:space:]]*$/ { match($0, /^ */); at = RLENGTH; inside = 1; next }
	inside && /^[[:space:]]*(#.*)?$/ { next }
	inside && match($0, /^ *- /) && RLENGTH - 2 >= at {
		p = substr($0, RLENGTH + 1)
		sub(/[[:space:]]+#.*$/, "", p)
		gsub(/^["\x27]|["\x27]$/, "", p)
		print FILENAME ":" FNR ":" p
		next
	}
	{ inside = 0 }' .github/workflows/*.yml)
if ((count == 0)); then
	echo "workflow-paths: found no path list at all: the check itself is broken" >&2
	exit 1
fi

files=$(git ls-files)
# shellcheck source=.githooks/lib/load.sh
. .githooks/lib/load.sh
for hook in pre-commit pre-push; do
	load_checks "$hook"
	for i in "${!c_whens[@]}"; do
		while IFS= read -r part; do
			[[ -n $part ]] || continue
			count=$((count + 1))
			if ! grep -qE "$part" <<<"$files"; then
				echo "::error file=.githooks/checks.sh::$hook \"${c_names[i]}\": $part matches no tracked file, so the check never runs for it"
				status=1
			fi
		done <<<"${c_whens[i]//|^/$'\n'^}"
	done
done
while read -r path user || [[ -n $path ]]; do
	[[ -n $path && $path != \#* ]] || continue
	count=$((count + 1))
	if ! grep -qxF "$path" <<<"$files"; then
		echo "::error file=.github/outside-paths::$path is gone, and is used by $user: leave a file there that runs the new one, or change them first and remove the line"
		status=1
	fi
done <.github/outside-paths
((status == 0)) && echo "workflow-paths: $count paths, each names a tracked file"
exit "$status"
