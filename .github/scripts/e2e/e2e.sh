#!/usr/bin/env bash
# The end-to-end suite: real workflows from GitHub through the real runner (docs/CI.md, "End to end").
#
#   e2e.sh check LABEL [BACKEND]    the suite, on the runners already serving LABEL
#   e2e.sh build BIN [tsan]         the runner; tsan: under ThreadSanitizer
#   e2e.sh rootfs BIN               the native backend's rootfs, in the cache's or made
#   e2e.sh rootfs-key               the rootfs's cache key
#   e2e.sh start BIN BACKEND LABEL  a pool of the runner, in the background
#   e2e.sh stop                     stops it with SIGTERM; fails if that takes over 60 s
#   e2e.sh races BACKEND            fails on a ThreadSanitizer report in the pass's logs
#   e2e.sh logs                     the runners' logs, for a failed job
set -euo pipefail
cd "$(dirname "$0")/../../.."

repo=${E2E_REPO:-Open-Blue/runner-bench}
ref=${E2E_REF:-main}
timeout=${E2E_TIMEOUT:-600}
suite_end=$((SECONDS + ${E2E_SUITE_LIMIT:-1800}))
hard_end=$((suite_end + 90))
out=${E2E_OUT:-${RUNNER_TEMP:-/tmp}/e2e}
mkdir -p "$out"
out=$(realpath "$out")
rootfs=/var/lib/zig-runner-e2e/rootfs
rootfs_container=zig-runner-e2e-rootfs

usage() {
	sed -n 's/^#   \(e2e\.sh .*\)/\1/p' "$0" >&2
	exit 2
}

build() {
	local bin scratch target=(-target x86_64-linux-musl)
	bin=${1:?}
	[[ $bin == /* ]] || bin=$PWD/$bin
	if [[ ${2:-} == tsan ]]; then target=(-fsanitize-thread); fi
	mkdir -p "$(dirname "$bin")"
	scratch=$(mktemp -d)
	cd runner
	# shellcheck source=.github/scripts/build/zig-modules.sh
	. ../.github/scripts/build/zig-modules.sh
	printf '%s' "e2e-$(git rev-parse --short HEAD)" >"$scratch/version"
	zig_modules "$scratch" "$scratch/version" -OReleaseSafe "${target[@]}"
	zig build-exe "${modules[@]}" --name runner -femit-bin="$bin"
	rm -rf "$scratch"
	"$bin" --version
	if [[ ${2:-} == tsan ]] && ! grep -qaF __tsan_init "$bin"; then
		echo "the runner was built without ThreadSanitizer" >&2
		exit 1
	fi
}

make_rootfs() { # BIN: the provisioned image as a directory, from E2E_ROOTFS_CACHE when it holds it
	local bin image prefix script conf cache=${E2E_ROOTFS_CACHE:-} recipe
	mkdir -p "$out"
	echo $$ >"$out/rootfs.pid"
	bin=$(realpath "${1:?}")
	read -r image _ < <("$bin" --provisioned-image=24.04-runner)
	script=$("$bin" --provision-script)
	recipe=$(printf 'image %s\narch %s\nprovision script sha256 %s\n' "$image" "$(dpkg --print-architecture)" \
		"$(printf '%s' "$script" | sha256sum | cut -d' ' -f1)")
	sudo rm -rf "$rootfs" "$rootfs.ok" "$rootfs.failed"
	sudo mkdir -p "$rootfs"
	if [[ -n $cache && -e $cache/rootfs.tar ]]; then
		if [[ $(cat "$cache/rootfs.recipe" 2>/dev/null) == "$recipe" ]] &&
			sudo tar -C "$rootfs" --numeric-owner -xpf "$cache/rootfs.tar"; then
			echo "rootfs: from the cache ($(du -sh "$cache/rootfs.tar" | cut -f1) tar, $image), no apt"
			sudo touch "$rootfs.ok"
			return
		fi
		echo "rootfs: not from the cache: its recipe is not this binary's, or it did not unpack; building"
		echo "rootfs: the cache's recipe: $(tr '\n' ';' <"$cache/rootfs.recipe" 2>/dev/null)"
		sudo rm -rf "$rootfs" && sudo mkdir -p "$rootfs"
	elif [[ -n $cache ]]; then
		echo "rootfs: not in the cache (none for this key); building"
	fi
	echo "rootfs: building from $image for $(dpkg --print-architecture), with the runner's provision script (apt-get, quiet: its progress is the waiting job's status lines)"
	prefix=$(.github/scripts/setup/apt.sh mirror-prefix "$(dpkg --print-architecture)" noble)
	if [[ -n $prefix ]]; then
		script="$prefix$script$(.github/scripts/setup/apt.sh mirror-suffix)"
	fi
	conf=/etc/apt/apt.conf.d/99zr-e2e
	echo "rootfs: apt held to IPv4, 5 retries, 20 s timeout (the build's own drop-in $conf)"
	script="mkdir -p /etc/apt/apt.conf.d && printf 'Acquire::ForceIPv4 \"true\";\\nAcquire::Retries \"5\";\\nAcquire::http::Timeout \"20\";\\n' >$conf && echo 'rootfs: apt held to IPv4, 5 retries, 20 s timeout' && $script && rm -f $conf"
	echo "rootfs: provisioning in container $rootfs_container"
	if docker run --name "$rootfs_container" "$image" sh -c "$script" &&
		docker export "$rootfs_container" | sudo tar -x -C "$rootfs"; then
		sudo touch "$rootfs/.zig-runner-provisioned"
		if [[ -n $cache && ${E2E_ROOTFS_CACHE_SAVE:-} == 1 ]]; then
			mkdir -p "$cache"
			# shellcheck disable=SC2024 # the file is the runner user's on purpose: actions/cache reads it
			sudo tar -C "$rootfs" --numeric-owner -cf - . >"$cache/rootfs.tar"
			printf '%s' "$recipe" >"$cache/rootfs.recipe"
			echo "rootfs: written for the cache, $(du -sh "$cache/rootfs.tar" | cut -f1) tar"
		fi
		sudo touch "$rootfs.ok"
		echo "rootfs: $image, provisioned, in $rootfs"
	else
		sudo touch "$rootfs.failed"
		echo "rootfs: provisioning $image failed" >&2
	fi
	docker rm "$rootfs_container" >/dev/null || true
}

rootfs_key() {
	local inputs
	inputs=$({
		sed -n '/^make_rootfs() {/,/^}/p' .github/scripts/e2e/e2e.sh
		cat runner/src/steps/ubuntu.zig runner/src/steps/set_up.zig .github/scripts/setup/apt.sh
	} | grep -vE '^[[:space:]]*(#|//|$)' | sha256sum | cut -c1-32)
	echo "e2e-rootfs-v1-$(uname -s)-$(dpkg --print-architecture)-$inputs"
}

rootfs_status() {
	local state fetched="" procs=""
	state=$(docker inspect -f '{{.State.Status}}' "$rootfs_container" 2>/dev/null) || state="not made yet"
	if [[ $state == running ]]; then
		fetched=$(docker exec "$rootfs_container" sh -c 'du -sk /var/lib/apt/lists /var/cache/apt/archives/partial /var/cache/apt/archives 2>/dev/null' |
			awk '{ printf "%s%s %d KiB", sep, $2, $1; sep = ", " }')
		procs=$(docker top "$rootfs_container" -eo pid,etime,args 2>/dev/null |
			awk 'NR > 1 { $1 = ""; sub(/^ +/, "") } NR > 1 && !/^[0-9:-]+ sh -c/ && /apt|dpkg|http/ {
				gsub(/ +/, " "); printf "%s[%s]", sep, substr($0, 1, 100); sep = " " }')
	fi
	echo "container $state; fetched: ${fetched:-nothing yet}; running: ${procs:-no apt or dpkg}; archive now: $(.github/scripts/setup/apt.sh probe "$(dpkg --print-architecture)" noble)"
}

wait_rootfs() { # until `e2e.sh rootfs` has left $rootfs.ok, or $rootfs.failed, at most $timeout s
	local start=$SECONDS deadline=$((SECONDS + timeout)) pid="" waited=0 next=60 status="none taken yet" said=0
	while ((SECONDS < deadline)); do
		if ((! said)) && grep -aqE '^(rootfs: (apt held|from the cache)|apt.sh: )' "$out/rootfs.log" 2>/dev/null; then
			grep -aE '^(rootfs: (apt held|from the cache|not (in|from) the cache)|apt.sh: )' "$out/rootfs.log" | head -n 8
			said=1
		fi
		waited=$((SECONDS - start))
		sudo test -e "$rootfs.ok" -o -e "$rootfs.failed" && break
		[[ -z $pid && -e $out/rootfs.pid ]] && pid=$(<"$out/rootfs.pid")
		if [[ -z $pid ]] && ((waited >= 30)); then
			echo "no native rootfs: e2e.sh rootfs never started (no $out/rootfs.pid)" >&2 && exit 1
		fi
		if [[ -n $pid ]] && ! kill -0 "$pid" 2>/dev/null; then
			sudo test -e "$rootfs.ok" -o -e "$rootfs.failed" && break
			echo "no native rootfs: e2e.sh rootfs (pid $pid) exited without a result; its log:" >&2
			tail -n 5 "$out/rootfs.log" >&2 2>/dev/null || true
			exit 1
		fi
		if ((waited >= next)); then
			status=$(rootfs_status)
			echo "waiting for the native rootfs, ${waited} s so far; rootfs.log: $(tail -n 1 "$out/rootfs.log" 2>/dev/null)"
			echo "  rootfs build at ${waited} s: $status"
			next=$((next + 60))
		fi
		sleep 1
	done
	((said)) || grep -aE '^(rootfs: (apt held|from the cache|not (in|from) the cache)|apt.sh: )' "$out/rootfs.log" 2>/dev/null | head -n 8 || true
	waited=$((SECONDS - start))
	sudo test -e "$rootfs.ok" ||
		{ echo "no native rootfs (e2e.sh rootfs): ${waited} s, and the build $(sudo test -e "$rootfs.failed" && echo failed || echo "is still running: $(rootfs_status)"); the last status before: $status" >&2 && exit 1; }
}

start() {
	local bin=${2:?} backend=${3:?} label=${4:?} log
	bin=$(realpath "$bin")
	: "${GH_APP_ID:?}" "${GH_APP_PRIVATE_KEY_FILE:?}"
	[[ $backend == native ]] || usage
	wait_rootfs
	.github/scripts/setup/allow-userns.sh
	log=$out/runner-$backend.log
	nohup sudo env TSAN_OPTIONS="suppressions=$PWD/.github/tsan.supp" GH_SCOPE="$repo" GH_APP_ID="$GH_APP_ID" \
		GH_APP_PRIVATE_KEY_FILE="$GH_APP_PRIVATE_KEY_FILE" \
		RUNNER_LABELS="self-hosted,linux,zig,$label" RUNNER_NAME_PREFIX="e2e-$backend" \
		RUNNER_COUNT=8 RUNNER_ADMISSION=false RUNNER_ZIG_SEED_VERSIONS= \
		RUNNER_TRUSTED_REFS="refs/heads/$ref" RUNNER_TRUSTED_EVENTS=workflow_dispatch \
		RUNNER_STOP_GRACE_SECS=30 RUNNER_NATIVE_ROOTFS="$rootfs" \
		"$bin" >"$log" 2>&1 &
	echo $! >"$out/runner.pid"
	echo "$backend" >"$out/runner.backend"
	echo "runner ($backend) started, serving $label on $repo; its log: $log"
}

stop() {
	local pid
	[[ -e $out/runner.pid ]] || return 0
	pid=$(<"$out/runner.pid")
	rm -f "$out/runner.pid"
	sudo kill -TERM "$pid" 2>/dev/null || return 0
	for _ in $(seq 60); do
		sudo kill -0 "$pid" 2>/dev/null || { echo "runner stopped" && return 0; }
		sleep 1
	done
	echo "::error::the runner did not stop within 60 s: killed (the facts below say why)" >&2
	stuck_runner "$pid" || true
	sudo kill -KILL "$pid" 2>/dev/null || true
	return 1
}

stuck_runner() { # PID: what a runner that ignored SIGTERM is doing
	local pid=${1:?} runner t f
	local backend=${backend:-$(cat "$out/runner.backend" 2>/dev/null || true)}
	echo "::group::${2:-why the runner did not stop}"
	local tree
	tree=$(ps -eo pid=,ppid= | awk -v root="$pid" '{ parent[$1] = $2 } END {
		for (p in parent) { q = p; while (q != "" && q != root && q != 1 && q != 0) q = parent[q]; if (q == root) print p }
		print root }' | sort -nu | paste -sd, -)
	echo "== process tree (PID $pid signalled)"
	sudo ps -o pid,ppid,pgid,stat,wchan:20,etime,args -p "$tree" 2>&1 || true
	runner=$(ps -o pid=,comm= -p "$tree" 2>/dev/null | awk '$2 ~ /^zig-runner/ { print $1; exit }')
	runner=${runner:-$pid}
	echo "== the runner is PID $runner"
	echo "== runner PID $runner: signal state and kernel stack of each thread"
	for t in /proc/"$runner"/task/*; do
		echo "-- thread ${t##*/}: $(sudo cat "$t/comm" 2>&1) state=$(sudo awk '{print $3}' "$t/stat" 2>&1) wchan=$(sudo cat "$t/wchan" 2>&1)"
		sudo grep -E '^(SigPnd|ShdPnd|SigBlk|SigIgn|SigCgt):' "$t/status" 2>&1 || true
		sudo cat "$t/stack" 2>&1 | head -n 8 || true
	done
	if command -v gdb >/dev/null; then
		echo "== userspace stacks"
		sudo gnutimeout 30 gdb -p "$runner" -batch -ex 'thread apply all bt' 2>&1 | tail -n 300 || true
	else
		echo "== gdb is not installed on this image: no userspace stacks"
	fi
	for f in "$out"/runner-*.log; do
		[[ -e $f ]] || continue
		echo "== the last 40 lines of $(basename "$f")"
		tail -n 40 "$f" | sed -E 's/(gh[opsu]|github_pat)_[A-Za-z0-9_]{20,}/***/g'
	done
	echo "::endgroup::"
}

races() { # BACKEND: fails on a ThreadSanitizer report in the pass's logs
	local backend=${1:?} f n total=0 stop
	stop="races-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
	echo "::stop-commands::$stop"
	for f in "$out/runner-$backend.log" "$out/logs/$backend-"*.log; do
		[[ -e $f ]] || continue
		n=$(grep -c 'WARNING: ThreadSanitizer' "$f" || true)
		((n > 0)) || continue
		total=$((total + n))
		echo "== $(basename "$f"): $n"
		awk '/WARNING: ThreadSanitizer/ { p = 1 } p { print } /^SUMMARY: ThreadSanitizer/ { p = 0; print "" }' "$f" |
			sed -E 's/(gh[opsu]|github_pat)_[A-Za-z0-9_]{20,}/***/g'
	done
	echo "::$stop::"
	if ((total > 0)); then
		echo "::error::e2e ($backend): $total ThreadSanitizer reports (above)"
		return 1
	fi
	echo "e2e ($backend): no ThreadSanitizer reports"
}

api() { gh api -H 'X-GitHub-Api-Version: 2022-11-28' "$@"; }
escapes=()
if gh api --help 2>&1 | grep -q -- --allow-escape-sequences; then escapes=(--allow-escape-sequences); fi
failures=0
fail() {
	echo "::error::e2e ($backend): $*"
	failures=$((failures + 1))
}

dispatch() { # WORKFLOW KEY=VALUE...
	local wf=$1 kv args=()
	shift
	for kv; do args+=(-f "inputs[${kv%%=*}]=${kv#*=}"); done
	api -X POST "repos/$repo/actions/workflows/$wf/dispatches" -f ref="$ref" "${args[@]}" >/dev/null
}

find_run() { # WORKFLOW TITLE: the run's ID, once it is listed
	local id err='' tries ef
	ef=$(mktemp)
	for tries in $(seq 60); do
		((SECONDS < suite_end)) || { echo "find_run $1 \"$2\": the suite's time ran out after $((tries - 1)) tries" >&2 && rm -f "$ef" && return 1; }
		if id=$(api "repos/$repo/actions/workflows/$1/runs?event=workflow_dispatch&per_page=50" \
			--jq ".workflow_runs[] | select(.display_title == \"$2\") | .id" 2>"$ef" | head -n1); then
			err=''
		else
			err=$(head -c 300 "$ef")
		fi
		[[ -n $id ]] && { rm -f "$ef" && echo "$id" && return 0; }
		sleep 3
	done
	rm -f "$ef"
	if [[ -n $err ]]; then
		echo "find_run $1 \"$2\": not found in 60 tries; the last API call failed: $err" >&2
	else
		echo "find_run $1 \"$2\": no run of that title among the 50 newest dispatches after 60 tries" >&2
	fi
	return 1
}

runner_exit_check() {
	local pid
	[[ -e $out/runner.pid ]] || return 0
	pid=$(<"$out/runner.pid")
	sudo kill -0 "$pid" 2>/dev/null && return 0
	fail "the runner (pid $pid) exited while its jobs were queued or running; the last of its log:"
	tail -n 20 "$out/runner-$backend.log" >&2 2>/dev/null || true
	exit 1
}

wait_run() {
	local deadline=$((SECONDS + timeout)) state="" last="" err="" errors=0 polls=0 ef why
	((deadline <= suite_end)) || deadline=$suite_end
	ef=$(mktemp)
	while ((SECONDS < deadline)); do
		runner_exit_check
		polls=$((polls + 1))
		if state=$(api "repos/$repo/actions/runs/$1" --jq '"\(.run_attempt) \(.status)"' 2>"$ef"); then
			last=$state
		else
			errors=$((errors + 1))
			err=$(head -c 300 "$ef")
			state=""
		fi
		[[ $state == "${2:-1} completed" ]] && {
			rm -f "$ef"
			return 0
		}
		sleep 5
	done
	rm -f "$ef"
	((deadline == suite_end)) && why="the suite's ${E2E_SUITE_LIMIT:-1800} s" || why="$timeout s"
	echo "wait_run $1, attempt ${2:-1}: gave up after $why; $polls polls, last answer '${last:-none}' (attempt status), $errors failed${err:+, the last: $err}" >&2
	return 1
}

jobs_of() { api "repos/$repo/actions/runs/$1/attempts/${2:-1}/jobs?per_page=50"; }
jobs_settled() { # ID [ATTEMPT]: the run's jobs once each has a conclusion
	local jobs="" raw="" ghosts
	for _ in $(seq 20); do
		raw=$(jobs_of "$@" 2>/dev/null) || raw=""
		jobs=$(distinct_jobs <<<"$raw" 2>/dev/null) || jobs=$raw
		jq -e '(.jobs | length) > 0 and all(.jobs[]; .status == "completed" and .conclusion != null and
			(.conclusion == "skipped" or ((.steps | length) > 0 and all(.steps[]; .conclusion != null))))' \
			<<<"$jobs" >/dev/null 2>&1 && break
		((SECONDS < hard_end)) || break
		sleep 3
	done
	ghosts=$(jq -rn --argjson raw "${raw:-null}" --argjson kept "${jobs:-null}" \
		'[($raw.jobs // [])[] | select(.id as $i | ([($kept.jobs // [])[] | .id] | index($i)) == null)
		 | "\(.name) (job \(.id), \(.status), no runner)"] | join(", ")' 2>/dev/null || true)
	[[ -z $ghosts ]] || echo "e2e: GitHub also lists, for jobs that ran: $ghosts; ignored (see distinct_jobs)" >&2
	printf '%s\n' "$jobs"
}

distinct_jobs() { # reads a list of jobs
	jq -c '.jobs |= (. as $all | map(. as $j | select(
		((.runner_name // "") != "" or .conclusion != null) or
		([$all[] | select(.name == $j.name and ((.runner_name // "") != "" or .conclusion != null))] | length) == 0)))'
}

run_conclusion() { # ID: the run's conclusion, re-read while it is still null
	local c=""
	for _ in $(seq 20); do
		c=$(api "repos/$repo/actions/runs/$1" --jq '.conclusion // empty' 2>/dev/null) || c=""
		[[ -n $c ]] && break
		((SECONDS < hard_end)) || break
		sleep 3
	done
	echo "$c"
}

uploads_failed() { # JOB_ID: what the runner under test says of the job's log uploads that failed
	grep -hF -- "kind=upload_failed job=$1 " "$out/runner-$backend.log" 2>/dev/null |
		sed -E 's/^error: kind=upload_failed job=[0-9]+ //' | tr '\n' ';' || true
}

log_budget=${E2E_LOG_WAIT:-60}
job_log() {
	local log why="" i tries=8 said
	said=$(uploads_failed "$1")
	[[ ${2:-} == skipped || $said == *"what=job_log"* ]] && tries=1
	for ((i = 1; i <= tries; i++)); do
		if log=$(api "${escapes[@]}" "repos/$repo/actions/jobs/$1/logs" 2>"$out/log.err") && [[ -n $log ]]; then
			printf '%s\n' "$log"
			return 0
		fi
		why=$(tr '\n' ' ' <"$out/log.err")
		((i < tries && log_budget >= 3 && SECONDS < hard_end)) || break
		sleep 3
		log_budget=$((log_budget - 3))
	done
	echo "(no log: ${why:-empty}${said:+; the runner: $said})"
}

record() { # WORKFLOW ATTEMPT JOBS_JSON: a row of timings.tsv for each job, with its log in $out/logs
	local wf=$1 attempt=$2 jobs=$3 id name conclusion queue run on
	while IFS=$'\t' read -r id name conclusion queue run; do
		job_log "$id" "$conclusion" >"$out/logs/$backend-$wf-$name-$attempt.log"
		on=none
		grep -qF 'Engine: native' "$out/logs/$backend-$wf-$name-$attempt.log" && on=native
		printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$backend" "$wf" "$name" "$attempt" \
			"$conclusion" "$on" "$queue" "$run" >>"$out/timings.tsv"
	done < <(jq -r 'def secs(a; b): try ((b | fromdateiso8601) - (a | fromdateiso8601)) catch "";
		.jobs[] | [.id, .name, .conclusion // "none", secs(.created_at; .started_at),
		secs(.started_at; .completed_at)] | @tsv' <<<"$jobs")
}

rerun_cache() { # ATTEMPT: reruns the `cache` job of the e2e run, as that attempt, and records it
	local job
	job=$(jobs_of "$main" $(($1 - 1)) | jq -r '[.jobs[] | select(.name == "cache")] | max_by(.id) | .id')
	if [[ -z $job ]] || ! api -X POST "repos/$repo/actions/jobs/$job/rerun" >/dev/null; then
		fail "e2e/cache: could not rerun it"
		return 0
	fi
	wait_run "$main" "$1" || { fail "e2e/cache, attempt $1: not done within $timeout s" && return 0; }
	record e2e "$1" "$(jobs_settled "$main" "$1" | jq '{jobs: [[.jobs[] | select(.name == "cache")] | max_by(.id)]}')"
}

check_attempt() { # ATTEMPT: that attempt of `cache` succeeded
	local state
	state=$(awk -F'\t' -v b="$backend" -v a="$1" '$1 == b && $3 == "cache" && $4 == a { print $5 }' "$out/timings.tsv")
	[[ $state == success ]] || fail "e2e/cache, attempt $1: ${state:-missing}, not success"
}

check_replay() { # ATTEMPT: that attempt of `cache` succeeded with its steps replayed
	local log=$out/logs/$backend-e2e-cache-$1.log
	check_attempt "$1"
	expect "$log" "Reused from" "e2e/cache, attempt $1"
	echo "rerun (attempt $1): $(grep -cF 'Reused from' "$log" || true) steps replayed"
}

stuck_run() { # ID: where a run that did not finish is, per job: its status, and the step it is in
	jobs_of "$1" 2>/dev/null | jq -r '.jobs[]? | "  \(.name): \(.status) \(.conclusion // "")" +
		(([.steps[]? | select(.status == "in_progress") | .name] | join(", ")) as $s | if $s == "" then "" else " (in step: \($s))" end)' >&2 || true
}

cancel_runs() { # The suite's runs, cancelled if still going, when it ends early
	local r
	for r in ${main:-} ${cancel:-}; do
		api -X POST "repos/$repo/actions/runs/$r/cancel" >/dev/null 2>&1 || true
	done
}

expect() { # FILE TEXT [WHAT]: the log has the line
	grep -qF -- "$2" "$1" && return 0
	if [[ $(head -c 8 "$1") == "(no log:" ]]; then
		fail "${3:-$(basename "$1" .log)}: no \"$2\", for the log is missing: $(<"$1")"
	else
		fail "${3:-$(basename "$1" .log)}: no \"$2\" in its log"
	fi
}

check() {
	label=${2:?}
	backend=${3:-native}
	local nonce tag jobs jobid state started running log=$out/runner-$backend.log
	if [[ -n ${E2E_GH_TOKEN:-} ]]; then
		export GH_TOKEN=$E2E_GH_TOKEN
	else
		unset GH_TOKEN GITHUB_TOKEN
	fi
	nonce=${E2E_NONCE:-${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-0}-$backend-$RANDOM}
	tag="$label-$nonce"
	mkdir -p "$out/logs"
	[[ -e $out/timings.tsv ]] ||
		printf 'backend\tworkflow\tjob\tattempt\tconclusion\tran_on\tqueue_s\tjob_s\n' >"$out/timings.tsv"

	echo "dispatching e2e.yml and e2e-cancel.yml at $repo@$ref for label $label (tag $tag)"
	dispatch e2e.yml label="$label" tag="$tag" nonce="$nonce" \
		zig_runner_ref="${E2E_ZIG_RUNNER_REF:-main}"
	dispatch e2e-cancel.yml label="$label" tag="$tag"
	main="" cancel=""
	trap cancel_runs EXIT
	main=$(find_run e2e.yml "e2e $tag") || { fail "the e2e run never appeared" && exit 1; }
	cancel=$(find_run e2e-cancel.yml "e2e-cancel $tag") || { fail "the e2e-cancel run never appeared" && exit 1; }
	echo "runs: https://github.com/$repo/actions/runs/$main and .../$cancel"

	started="" running=0
	local hog_end=$((SECONDS + timeout)) last_resort=$((timeout / 10))
	((hog_end <= suite_end)) || hog_end=$suite_end
	while ((SECONDS < hog_end)); do
		runner_exit_check
		jobs=$(jobs_of "$cancel" 2>/dev/null) || jobs=""
		state=$(jq -r '.jobs[0].steps[]? | select(.name == "Hog") | .status' <<<"$jobs" 2>/dev/null) || state=""
		[[ $state == in_progress || $state == completed ]] && { started=1 && break; }
		jobid=$(jq -r '.jobs[0].id // empty' <<<"$jobs" 2>/dev/null) || jobid=""
		if [[ -n $jobid ]] && grep -qE "^\[job $jobid step [0-9]+ stdout\] e2e-hog started\r?$" "$log" 2>/dev/null; then
			started=1 && break
		fi
		if jq -e '.jobs[0] | .status == "in_progress" and ((.runner_name // "") != "")' <<<"$jobs" >/dev/null 2>&1; then
			running=$((running + 1))
		else
			running=0
		fi
		if ((running >= last_resort)); then
			echo "e2e-cancel: neither the runner's log nor the step list shows Hog after $((running * 5)) s of the job running; cancelling anyway"
			stuck_run "$main" >&2
			stuck_run "$cancel" >&2
			[[ ! -e $out/runner.pid ]] || stuck_runner "$(<"$out/runner.pid")" "the runner's jobs report no step"
			started=1 && break
		fi
		sleep 5
	done
	if [[ -n $started ]]; then
		sleep 3
	else
		fail "e2e-cancel: its Hog step never started, within $timeout s or the suite's ${E2E_SUITE_LIMIT:-1800} s"
		stuck_run "$cancel"
	fi
	api -X POST "repos/$repo/actions/runs/$cancel/cancel" >/dev/null ||
		echo "e2e-cancel: gh said the cancel request failed (above); the run's conclusion decides"

	wait_run "$main" || { fail "e2e: not done within $timeout s (the suite's limit is ${E2E_SUITE_LIMIT:-1800} s)" && stuck_run "$main" && exit 1; }
	wait_run "$cancel" || { fail "e2e-cancel: not done within $timeout s (the suite's limit is ${E2E_SUITE_LIMIT:-1800} s)" && stuck_run "$cancel" && exit 1; }

	jobs=$(jobs_settled "$main")
	record e2e 1 "$jobs"
	local job
	for job in toolcache service docker js files secret cache; do
		state=$(jq -r --arg j "$job" '.jobs[] | select(.name == $j) | .conclusion' <<<"$jobs")
		[[ $state == success ]] || fail "e2e/$job: ${state:-missing}, not success"
		expect "$out/logs/$backend-e2e-$job-1.log" "e2e-ok $job" "e2e/$job"
	done
	expect "$out/logs/$backend-e2e-service-1.log" "redis: +PONG" e2e/service
	expect "$out/logs/$backend-e2e-docker-1.log" "docker-step-ok" e2e/docker
	expect "$out/logs/$backend-e2e-js-1.log" "js-action-ok" e2e/js
	expect "$out/logs/$backend-e2e-files-1.log" "path-ok" e2e/files
	expect "$out/logs/$backend-e2e-secret-1.log" "secret=***" e2e/secret
	expect "$out/logs/$backend-e2e-secret-1.log" "added=***" e2e/secret
	! grep -qE 'added-[0-9a-f]{16}' "$out/logs/$backend-e2e-secret-1.log" ||
		fail "e2e/secret: a value given to ::add-mask:: is in its log unmasked"

	jobs=$(jobs_settled "$cancel")
	record e2e-cancel 1 "$jobs"
	state=$(run_conclusion "$cancel")
	[[ $state == cancelled ]] || fail "e2e-cancel: the run is $state, not cancelled"
	state=$(jq -r '[.jobs[0].steps[] | "\(.name)=\(.conclusion)"] | join(" ")' <<<"$jobs")
	[[ $state == *"Hog=cancelled"* && $state == *"Always=success"* && $state == *"On cancel=success"* && $state != *"After=success"* ]] ||
		fail "e2e-cancel: steps $state; expected Hog cancelled, Always and On cancel to succeed, After not to run"
	expect "$out/logs/$backend-e2e-cancel-hog-1.log" "e2e-hog started" e2e-cancel
	expect "$out/logs/$backend-e2e-cancel-hog-1.log" "e2e-always ran" e2e-cancel
	expect "$out/logs/$backend-e2e-cancel-hog-1.log" "e2e-cancelled ran" e2e-cancel

	rerun_cache 2
	check_attempt 2
	rerun_cache 3
	check_replay 3

	trap - EXIT
	echo "timings ($backend):"
	awk -F'\t' -v b="$backend" '$1 == b' "$out/timings.tsv" | cut -f2- | column -t -s $'\t'
	if [[ $backend == native && -e $out/runner-native.log ]]; then
		echo "phases (native):"
		NATIVE_PHASES_BY_JOB=1 .github/scripts/e2e/native-phases.sh "$out/runner-native.log" || true
	fi
	if ((failures > 0)); then
		echo "e2e ($backend): $failures failed; job logs in $out/logs"
		exit 1
	fi
	echo "e2e ($backend): every check passed"
}

logs() { # with workflow commands off and tokens cut out
	local f stop
	for f in "$out"/rootfs.log "$out"/runner-*.log; do
		[[ -e $f ]] || continue
		stop="e2e-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
		echo "::group::$(basename "$f")"
		echo "::stop-commands::$stop"
		tail -n 300 "$f" | sed -E 's/(gh[opsu]|github_pat)_[A-Za-z0-9_]{20,}/***/g'
		echo "::$stop::"
		echo "::endgroup::"
	done
}

case ${1:-} in
build) build "${2:?}" "${3:-}" ;;
rootfs) make_rootfs "${2:?}" ;;
rootfs-key) rootfs_key ;;
start) start "$@" ;;
stop) stop ;;
logs) logs ;;
distinct-jobs) distinct_jobs ;;
races) races "${2:?}" ;;
check) check "$@" ;;
*) usage ;;
esac
