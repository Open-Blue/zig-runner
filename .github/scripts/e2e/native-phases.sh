#!/usr/bin/env bash
# Where native jobs' time goes: medians of the "native phases" lines in a runner's log.
#
#   native-phases.sh [LOG...]           a runner's log, or stdin
set -euo pipefail

order="store sweep dir cgroup resolver slot nat netns image provision caches actions base claim
spawn namespaces idmap overlay binds root run exit unshift size record sync sync_wb sync_fsync sync_meta syncfs rename flatten
services cgroup_rm tool_walk veth_rm tree_rm collect_touch collect_syncdir collect_scan collect_evict collect_rest collect upkeep"

table() {
	awk -v order="$order" '
	function sort(a, n,   i, j, t) {
		for (i = 2; i <= n; i++) {
			t = a[i]
			for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]
			a[j + 1] = t
		}
	}
	function pct(list, p,   a, n) {
		n = split(list, a, " ")
		if (n == 0) return 0
		sort(a, n)
		return a[int((n - 1) * p + 0.5) + 1]
	}
	function count(list,   a) { return split(list, a, " ") }
	BEGIN { setup = "store sweep dir cgroup resolver slot nat netns image provision caches actions base"
		teardown = "services cgroup_rm tool_walk veth_rm tree_rm collect" }
	{
		# A jobs store upkeep that ran after its end returned (`collector.zig`) has a line of its
		# own, naming the jobs it served: its parts count as samples like the jobs, its total as
		# `upkeep` (`collect` is then only the hand-over), once for the line.
		up = index($0, "store upkeep of job(s) ")
		at = index($0, "native phases (ms): ")
		if (up > 0) {
			at = index($0, "(ms): ")
			if (at == 0) next
			rest = substr($0, at + 6)
			upkeeps++
		} else {
			if (at == 0) next
			jobs++
			rest = substr($0, at + 20)
		}
		n = split(rest, kv, " ")
		su = 0; td = 0
		for (i = 1; i <= n; i++) {
			eq = index(kv[i], "=")
			if (eq == 0) continue
			name = substr(kv[i], 1, eq - 1)
			if (up > 0 && name == "collect") name = "upkeep"
			m = split(substr(kv[i], eq + 1), v, ",")
			total = 0
			for (k = 1; k <= m; k++) { samples[name] = samples[name] " " v[k]; total += v[k] }
			totals[name] = totals[name] " " total
			if (index(" " setup " ", " " name " ")) su += total
			if (up == 0 && index(" " teardown " ", " " name " ")) td += total
		}
		if (up > 0) next
		setups = setups " " su
		teardowns = teardowns " " td
	}
	END {
		if (jobs == 0) { print "no native phases lines"; exit }
		printf "%d jobs", jobs
		if (upkeeps > 0) printf ", %d upkeep passes off the jobs path", upkeeps
		printf "\n"
		printf "%-11s %7s %9s %9s %9s %12s\n", "phase (ms)", "samples", "median", "p90", "max", "per job"
		n = split(order, names, /[ \n]+/)
		for (i = 1; i <= n; i++) {
			p = names[i]
			if (!(p in samples)) continue
			printf "%-11s %7d %9.1f %9.1f %9.1f %12.1f\n", p, count(samples[p]), pct(samples[p], 0.5),
				pct(samples[p], 0.9), pct(samples[p], 1), pct(totals[p], 0.5)
		}
		printf "set-up median %.1f ms, teardown median %.1f ms\n", pct(setups, 0.5), pct(teardowns, 0.5)
	}'
}

input=$(cat "$@")
printf '%s\n' "$input" | table
if [[ ${NATIVE_PHASES_BY_JOB:-} == 1 ]]; then
	names=$(printf '%s\n' "$input" | sed -nE "s/.*job [^ ]+ '([^']*)': native phases.*/\1/p" | sort -u)
	upkeep_of() { # NAME: the upkeep lines that name one of its jobs
		local ids
		ids=$(printf '%s\n' "$input" | grep -F "'$1': native phases" | sed -nE "s/.*job ([0-9]+) '.*/\1/p" | paste -sd'|')
		[[ -n $ids ]] && printf '%s\n' "$input" | grep -E "store upkeep of job\(s\) ([0-9]+,)*($ids)[, ]" || true
	}
	while IFS= read -r name; do
		[[ -n $name ]] || continue
		printf '\n%s: ' "$name"
		{
			printf '%s\n' "$input" | grep -F "'$name': native phases"
			upkeep_of "$name"
		} | table
	done <<<"$names"
fi
