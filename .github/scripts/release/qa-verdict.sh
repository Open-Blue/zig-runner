#!/usr/bin/env bash
# The QA ring's verdict on one commit of main (#550, ring 3; docs/CI.md, "The QA ring"), and the
# query release.yml asks of it before it publishes a tag.
#
#   qa-verdict.sh decide OUT.json       qa.yml's verdict job: this run's verdict, written to OUT.json
#                                       and the job's summary; exits 1 unless it is a pass
#   qa-verdict.sh query SHA [LANE...]   exits 0 when SHA's latest QA run on main has a passing
#                                       "QA verdict" (and a passing "QA (LANE)" for each LANE named),
#                                       saying which run; 1 when it has none, or it failed
#
# A pass is: the build of the commit's release binaries passed, every lane QA_POOL named (x86_64,
# arm64) passed, and the commit's own runner already served real jobs: the merge queue's "End to
# end" (e2e.yml) on this same commit passed. The queue fast-forwards main to the commit it tested,
# so a commit that reached main through it has one; one pushed past the queue has none, and fails
# here, as a release from it would ship a runner no real job ran on.
#
# `decide` takes the jobs' results from the environment: QA_LANES (the lanes as a JSON array),
# QA_BUILD and QA_TESTS (`needs.<job>.result`), and the run's own GITHUB_SHA, GITHUB_REPOSITORY,
# GITHUB_SERVER_URL and GITHUB_RUN_ID. Both read the Actions API with GH_TOKEN (Actions: read).
# Runs are looked up by workflow file, event and branch, not by a check's name, which any
# workflow (a pull request's too) can give one of its jobs.
set -euo pipefail

api_url=${GITHUB_API_URL:-https://api.github.com}
repo=${GITHUB_REPOSITORY:-Open-Blue/zig-runner}

usage() {
	sed -n 's/^#   \(qa-verdict\.sh .*\)/\1/p' "$0" >&2
	exit 2
}

api() {
	curl -fsS --retry 3 --max-time 30 \
		-H "Authorization: Bearer ${GH_TOKEN:?GH_TOKEN: a token that reads Actions}" \
		-H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
		"$api_url/repos/$repo/$1"
}

# runs WORKFLOW SHA EVENTS: the ids of WORKFLOW's runs on SHA from one of EVENTS (a jq array) on
# main (or the merge queue's branch for main), newest first.
runs() {
	api "actions/workflows/$1/runs?head_sha=$2&per_page=100" | jq -r --argjson events "$3" '
		[.workflow_runs[] | select(.event as $e | $events | index($e))
			| select(.head_branch == "main" or (.head_branch | startswith("gh-readonly-queue/main/")))]
		| sort_by(.run_started_at) | reverse | .[].id'
}

# conclusions RUN NAME: the conclusion of each of RUN's latest jobs named NAME, one a line.
conclusions() {
	api "actions/runs/$1/jobs?filter=latest&per_page=100" |
		jq -r --arg name "$2" '.jobs[] | select(.name == $name) | .conclusion // .status'
}

decide() {
	local out=${1:?} sha=${GITHUB_SHA:?} lanes=${QA_LANES:?} build=${QA_BUILD:?} tests=${QA_TESTS:?}
	local e2e=missing reasons=() run id c seen
	[[ $build == success ]] || reasons+=("the build of the commit's binaries: $build")
	[[ $tests == success ]] || reasons+=("the lanes $(jq -r 'join(", ")' <<<"$lanes"): $tests")
	# The merge queue's End to end on this commit: every one that ran (not skipped) passed, and one did.
	if ! run=$(runs e2e.yml "$sha" '["merge_group"]'); then
		e2e=unreadable
	else
		seen=0
		for id in $run; do
			while read -r c; do
				[[ -z $c || $c == skipped ]] && continue
				seen=1
				[[ $c == success ]] || e2e=$c
			done < <(conclusions "$id" "End to end")
			((seen)) && break
		done
		((seen)) && [[ $e2e == missing ]] && e2e=success
	fi
	[[ $e2e == success ]] || reasons+=("the merge queue's End to end on this commit: $e2e")
	jq -n --arg sha "$sha" --argjson lanes "$lanes" --arg build "$build" --arg tests "$tests" \
		--arg e2e "$e2e" --arg run "${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/${GITHUB_RUN_ID:-0}" \
		--args '{sha: $sha, verdict: (if $ARGS.positional | length == 0 then "pass" else "fail" end),
			lanes: $lanes, build: $build, lanes_result: $tests, end_to_end: $e2e,
			reasons: $ARGS.positional, run: $run}' "${reasons[@]}" >"$out"
	{
		echo "### QA verdict: $(jq -r .verdict "$out")"
		echo
		echo "Commit $sha, lanes $(jq -r 'join(", ")' <<<"$lanes"): build $build, lanes $tests, the merge queue's End to end $e2e."
		for c in "${reasons[@]}"; do echo "- failed: $c"; done
	} | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
	((${#reasons[@]} == 0))
}

query() {
	local sha=${1:?} id c lane bad=0
	shift
	if ! id=$(runs qa.yml "$sha" '["push","workflow_dispatch"]'); then
		echo "qa-verdict: cannot read $repo's QA runs (no qa.yml, or the token cannot read Actions)" >&2
		return 1
	fi
	id=${id%%$'\n'*}
	if [[ -z $id ]]; then
		echo "qa-verdict: $sha has no QA run on main" >&2
		return 1
	fi
	c=$(conclusions "$id" "QA verdict" | head -n 1) || c=unreadable
	echo "qa-verdict: $sha: QA verdict ${c:-missing} (${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/$id)"
	[[ $c == success ]] || bad=1
	for lane in "$@"; do
		c=$(conclusions "$id" "QA ($lane)" | head -n 1) || c=unreadable
		echo "qa-verdict: $sha: QA ($lane) ${c:-missing}"
		[[ $c == success ]] || bad=1
	done
	return "$bad"
}

case ${1:-} in
decide) decide "${2:-}" ;;
query)
	(($# >= 2)) || usage
	shift
	query "$@"
	;;
*) usage ;;
esac
