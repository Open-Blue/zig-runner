#!/usr/bin/env bash
# Reports a scheduled workflow's failure as an issue.
#
#   NEEDS='toJSON(needs)' RUN_URL=URL GH_TOKEN=TOKEN [ISSUE_TITLE=TITLE] nightly-issue.sh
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
