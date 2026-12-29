#!/usr/bin/env bash
# The QA ring's verdict on a commit of main (docs/CI.md, "The QA ring").
#
#   qa-verdict.sh decide OUT.json       this run's verdict; exits 1 unless it is a pass
#   qa-verdict.sh query SHA [LANE...]   exits 0 when SHA passed QA (and each LANE)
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

runs() { # WORKFLOW SHA EVENTS: the ids of WORKFLOW's runs on SHA from one of EVENTS
	api "actions/workflows/$1/runs?head_sha=$2&per_page=100" | jq -r --argjson events "$3" '
		[.workflow_runs[] | select(.event as $e | $events | index($e))
			| select(.head_branch == "main" or (.head_branch | startswith("gh-readonly-queue/main/")))]
		| sort_by(.run_started_at) | reverse | .[].id'
}

conclusions() { # RUN NAME: the conclusion of each of RUN's latest jobs named NAME, one a line
	api "actions/runs/$1/jobs?filter=latest&per_page=100" |
		jq -r --arg name "$2" '.jobs[] | select(.name == $name) | .conclusion // .status'
}

decide() {
	local out=${1:?} sha=${GITHUB_SHA:?} lanes=${QA_LANES:?} build=${QA_BUILD:?} tests=${QA_TESTS:?}
	local e2e=missing reasons=() run id c seen
	[[ $build == success ]] || reasons+=("the build of the commit's binaries: $build")
	[[ $tests == success ]] || reasons+=("the lanes $(jq -r 'join(", ")' <<<"$lanes"): $tests")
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
