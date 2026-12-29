#!/usr/bin/env bash
# Cancels a merge group's runs once a required check has failed (docs/CI.md, "merge queue").
#
#   QUEUE_WATCH_ALSO=PREFIX    checks no ruleset requires, watched too
#   QUEUE_WATCH_POLL=30        seconds between looks
set -euo pipefail

: "${GITHUB_TOKEN:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_SHA:?}" "${GITHUB_RUN_ID:?}" "${BASE_BRANCH:?}"
BASE_BRANCH=${BASE_BRANCH#refs/heads/}
api=${GITHUB_API_URL:-https://api.github.com}
poll=${QUEUE_WATCH_POLL:-30}
self=${QUEUE_WATCH_NAME:-Queue fail-fast}
also=${QUEUE_WATCH_ALSO:-}

call() {
	local method=$1 path=$2
	curl -fsS --retry 3 --retry-all-errors -X "$method" \
		-H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
		-H "X-GitHub-Api-Version: 2022-11-28" "$api/$path"
}

required=$(call GET "repos/$GITHUB_REPOSITORY/rules/branches/$BASE_BRANCH?per_page=100" |
	jq -c '[.[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | unique')
if [[ $required == '[]' ]]; then
	echo "queue-fail-fast: $BASE_BRANCH requires no check: nothing to watch"
	exit 0
fi
echo "queue-fail-fast: watching $(jq length <<<"$required") required checks of $GITHUB_SHA"

cancel_all() {
	local id
	for id in $(call GET "repos/$GITHUB_REPOSITORY/actions/runs?head_sha=$GITHUB_SHA&per_page=100" |
		jq -r --argjson self "$GITHUB_RUN_ID" '.workflow_runs[] | select(.status != "completed" and .id != $self) | .id'); do
		echo "queue-fail-fast: cancelling run $id"
		call POST "repos/$GITHUB_REPOSITORY/actions/runs/$id/cancel" >/dev/null || echo "::warning title=queue-fail-fast::could not cancel run $id"
	done
	echo "queue-fail-fast: cancelling this run ($GITHUB_RUN_ID)"
	call POST "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/cancel" >/dev/null || echo "::warning title=queue-fail-fast::could not cancel this run"
}

idle=0
while :; do
	if ! runs=$(call GET "repos/$GITHUB_REPOSITORY/commits/$GITHUB_SHA/check-runs?per_page=100"); then
		echo "queue-fail-fast: could not read the checks; looking again in ${poll}s"
		sleep "$poll"
		continue
	fi
	verdict=$(jq -r --argjson req "$required" --arg self "$self" --arg also "$also" '
		[.check_runs[] | select(.name | IN($req[]))] as $r
		| [.check_runs[] | select((.name | IN($req[])) or ($also != "" and (.name | startswith($also))))] as $watched
		| ($watched | map(select(.status == "completed" and (.conclusion | IN("success", "skipped", "neutral") | not))) | map(.name) | unique) as $failed
		| ($req - ($r | map(select(.status == "completed")) | map(.name))) as $waiting
		| ([.check_runs[] | select(.status != "completed" and .name != $self)] | length) as $going
		| if ($failed | length) > 0 then "failed\t" + ($failed | join(", "))
		  elif ($waiting | length) == 0 then "passed"
		  elif $going == 0 then "ended\t" + ($waiting | join(", "))
		  else "waiting\t" + ($waiting | length | tostring) end' <<<"$runs")
	case $verdict in
	failed*)
		echo "::error title=queue-fail-fast::required check failed: ${verdict#*$'\t'}; this group cannot merge, so its other runs are cancelled"
		cancel_all
		exit 1
		;;
	passed)
		echo "queue-fail-fast: every required check passed or was skipped"
		exit 0
		;;
	ended*)
		idle=$((idle + 1))
		if ((idle < 3)); then # between a job and the ones that need it, nothing runs for a moment
			sleep "$poll"
			continue
		fi
		echo "queue-fail-fast: nothing is running and these never reported: ${verdict#*$'\t'}"
		exit 0
		;;
	esac
	idle=0
	sleep "$poll"
done
