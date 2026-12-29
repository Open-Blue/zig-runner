#!/usr/bin/env bash
# Every path a workflow lists under `paths:` or `paths-ignore:` names a tracked file. A file that was
# moved or removed leaves its old path behind, and the workflow then stops running for it, with
# nothing to show for it. Run by CI's "Workflows" job and the pre-push hook.
set -euo pipefail
cd "${1:-$(dirname "$0")/../../..}"

status=0
count=0
while IFS=: read -r file line path; do
	count=$((count + 1))
	# GitHub's globs are git's, near enough: `**` is any depth. A `!` takes paths out again.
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

# The same for the git hooks' `when=` patterns: each `^...` part of one matches a tracked file.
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
((status == 0)) && echo "workflow-paths: $count paths, each names a tracked file"
exit "$status"
