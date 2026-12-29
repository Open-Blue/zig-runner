#!/usr/bin/env bash
# A scheduled workflow's result (analysis nightly, compare weekly) as an issue, so that a night that fails, or is cut off at a
# job's time limit, is seen: a scheduled run has no pull request to turn red, and its eight stress
# jobs ran into their limit four nights in a row before anyone looked.
#
#   nightly-issue.sh
#
# A night with a job that did not succeed opens the issue, or adds a comment to the open one; the
# next night that passes closes it. One issue at a time, found by its title.
#
# Environment: NEEDS (the workflow's `toJSON(needs)`), ISSUE_TITLE (default the nightly's), RUN_URL, GH_TOKEN (issues: write),
# GITHUB_REPOSITORY.
set -euo pipefail
title=${ISSUE_TITLE:-The nightly analysis run does not pass}

bad=$(jq -r 'to_entries[] | select(.value.result != "success") | "- `\(.key)`: \(.value.result)"' <<<"$NEEDS")
open=$(gh issue list --repo "$GITHUB_REPOSITORY" --state open --limit 100 --search "in:title \"$title\"" \
	--json number,title | jq -r --arg title "$title" '[.[] | select(.title == $title)][0].number // empty')

if [[ -z $bad ]]; then
	echo "nightly-issue: every job passed"
	if [[ -n $open ]]; then
		gh issue close "$open" --repo "$GITHUB_REPOSITORY" --comment "Every job passed in [this run]($RUN_URL)."
	fi
	exit 0
fi

echo "nightly-issue: did not pass:"
echo "$bad"
body="These jobs did not pass in [this run]($RUN_URL). A job cut off at its time limit is \`cancelled\` or \`failure\`.

$bad"
if [[ -n $open ]]; then
	gh issue comment "$open" --repo "$GITHUB_REPOSITORY" --body "$body"
else
	gh issue create --repo "$GITHUB_REPOSITORY" --title "$title" --label bug --body "$body"
fi
