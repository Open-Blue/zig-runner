#!/usr/bin/env bash
# The merge queue's fail-fast: CI's "Queue fail-fast" job (ci.yml, merge groups only). It watches
# the merge group's commit, and when a check the base branch's rulesets require has failed, it
# cancels every workflow run of that commit still going (ci's own last), so the group's other jobs
# stop holding runners for a group that cannot merge. It ends when one has failed (exit 1, naming
# it) or when every required check has passed or been skipped (exit 0).
#
# Why: the queue does not take an entry out at its first failure. A group holds the changes of the
# entries ahead of it, and GitHub waits for those before deciding which one broke it; meanwhile the
# failed group's other jobs ran on, a dozen of them waiting minutes each for the free plan's few
# hosted runners, ahead of groups that could still merge (#784's, 2026-12-18). Cancelling is right
# either way: if the entries ahead pass, this one is taken out; if one of them fails, this one is
# built again without it, as a new commit with new runs.
#
#   queue-fail-fast.sh
#
# Environment: GITHUB_TOKEN (Actions: write, to cancel; Checks: read), GITHUB_REPOSITORY,
# GITHUB_SHA (the merge group's commit), GITHUB_RUN_ID (this run, cancelled last), BASE_BRANCH (the
# group's base, `main` or `refs/heads/main`), QUEUE_WATCH_ALSO (the start of the names of checks no
# ruleset has, whose failure counts as a required one's: the parts a required check waits for, which
# would otherwise be known to have failed only once the last part ends), QUEUE_WATCH_POLL (seconds between looks, 30). Each look is one request:
# the job token's 1,000 an hour per repository are shared by every job.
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

# The checks the branch's active rulesets require (repository and organisation ones alike).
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
	echo "queue-fail-fast: cancelling this run ($GITHUB_RUN_ID), its own other jobs with it"
	call POST "repos/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID/cancel" >/dev/null || echo "::warning title=queue-fail-fast::could not cancel this run"
}

idle=0
while :; do
	# A look that fails is not a verdict: the next one may answer. (Under `set -e` a failed
	# substitution in an assignment would end the script, so it is caught here.)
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
		# Nothing is going and some required check has not reported. Between a job ending and
		# the jobs that need it starting there is a moment with nothing going, so only three such
		# looks in a row end the watch: a check that never reports is not this job's to judge.
		idle=$((idle + 1))
		if ((idle < 3)); then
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
