#!/usr/bin/env bash
# Live checks of the Gitea and Forgejo support (#520) against a real instance: a throwaway Gitea or
# Forgejo (a container, published on 127.0.0.1), the real runner binary (native backend, no engine)
# in a privileged container with a memory limit, as the native tests run it, and workflows
# dispatched through the instance's API. What they check:
#
#   actions    `uses:` as Gitea's model reads it: a bare owner/repo@ref (the instance's default
#              actions URL, configured as the instance itself here), `self:`, an absolute URL, a directory of the
#              action's repository, and `$/path` of the workflow's own repository
#   env        the variables the instance's own runner sets (GITEA_*, FORGEJO_*, no trailing slash
#              on GITHUB_SERVER_URL, no token in the environment; docs/GITEA.md)
#   services   a service reached by name and on localhost, and started with the workflow's `cmd:`
#   features   the checkout of the workflow's repository, outputs, a masked secret, a failing step
#              (the run must end `failure`)
#   cache-*    actions/cache v4 and v3 against the runner's cache service: a save, a restore in a
#              later run by the key and by a restore key's prefix, a miss, and a fork's pull request
#              (from an organization's fork) whose save a trusted run after it does not restore
#   replay     the same workflow twice: the second run's unchanged step must come from the step cache
#              (what it wrote is the first run's), though the forge's variables name another run
#   burst      three jobs at once for the pool's three runners; on Forgejo 14 and later they must
#              come in one fetch (`taskCapacity`, the runner's log says so)
#   oidc       Forgejo 15 and later only: `enable-openid-connect: true`, and an id token requested
#              with ACTIONS_ID_TOKEN_REQUEST_URL and _TOKEN by a run step (curl) and an action
#              (getIDToken), its claims checked
#   queue      with no runner yet, `zig-runner scale` looking at the instance's queue: the burst's
#              three jobs, waiting, ask for the machine with their label (with --setup-only too,
#              given --bin)
#   pick       Forgejo 15 and later only: the runner again with RUNNER_FORGEJO_JOB_PICK=user and a
#              read-only API token; a job must be taken by its handle (the runner's log says so)
#   cluster    with pick, a second runner of its own (its state, store and name) beside it, the two
#              as a cluster (RUNNER_CLUSTER_PEERS): the burst again, which both pick from, each
#              saying it is one of two; how many each took and the races lost are printed
#   lost       Forgejo 15 and later only: the runner again, through a proxy that loses the first
#              answer with a task (forge-live-proxy.py); the fetch after it, with the same request
#              key, must be answered that task, and the run must end `success`
#
#   forge-live.sh --forge gitea|forgejo --bin PATH [--out DIR] [--setup-only | --speed N]
#       --forge       which instance to start (ZR_FORGE_IMAGE overrides its image)
#       --bin         the runner (a static musl build: e2e.sh build)
#       --out         where the runner's log and the run logs go (a new directory under $ZR_FORGE_DIR)
#       --setup-only  start the instance, make the repositories and the registration token, check
#                     that they are there and stop (no runner, nothing privileged)
#       --speed       not the checks: N runs of the `speed` workflow, one at a time, whose times the
#                     runner's log has (speed-compare.sh)
#
# Environment: ZR_FORGE_HOST (the instance's address; the VM's own address, or the loopback for --setup-only),
# ZR_FORGE_DIR (~/.cache/zr-forge-live), ZR_FORGE_PORT (3398; the proxy's is the next), ZR_FORGE_LOCK
# (~/.cache/zig-runner-locks/root-tests.lock, held while the runner's container runs). The
# containers and the token files are removed when it ends. The steps reach the instance at
# 127.0.0.1:<port>, which the runner makes reachable from a job's network (gitea/reach.zig); a
# container's name does not resolve there.
set -euo pipefail
main() {
	forge=gitea bin="" out="" setup_only=0 speed=0
	dir=${ZR_FORGE_DIR:-$HOME/.cache/zr-forge-live}
	while (($#)); do
		case $1 in
		--forge) forge=$2 && shift 2 ;;
		--bin) bin=$2 && shift 2 ;;
		--out) out=$2 && shift 2 ;;
		--setup-only) setup_only=1 && shift ;;
		--speed) speed=$2 && shift 2 ;;
		*) sed -n '2,/^set -e/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1 && exit 2 ;;
		esac
	done
	case $forge in
	gitea)
		image=${ZR_FORGE_IMAGE:-gitea/gitea@sha256:8967bf9deaf3c5c4adae13519436dc1b20c646ac83fe37ae810c933a1045227d}
		cli=gitea prefix=GITEA
		# Gitea takes `github` or `self`; Forgejo any URL.
		default_actions=self
		;;
	forgejo)
		image=${ZR_FORGE_IMAGE:-data.forgejo.org/forgejo/forgejo@sha256:c0fddfc04075e4198cc8e075fe6a1182984a5a7d5951c3a3c39b7fba2f10fbce}
		cli=forgejo prefix=FORGEJO
		default_actions=
		;;
	*) echo "forge-live: --forge is gitea or forgejo" >&2 && exit 2 ;;
	esac
	# The runner's container: Ubuntu 24.04 by digest. It is privileged (the native backend makes
	# namespaces, mounts and cgroups, and its network rules, `nft`, are for this ephemeral VM only:
	# a FORWARD chain that drops, as Docker leaves one; never on a machine that routes).
	base=${ZR_FORGE_BASE:-ubuntu:24.04@sha256:2198e4c65076e9cb0b3d695219df667c0e3b0072da64ca3c2648aca17dcecaf5}
	port=${ZR_FORGE_PORT:-3398}
	# The instance's address as a job reaches it: the VM's own, not the loopback, so that the
	# addresses the instance puts in its answers (the artifact service's upload URLs are made from
	# its ROOT_URL) are ones a job's network reaches too (`gitea/reach.zig` opens them).
	# A local --setup-only keeps to the loopback (it runs no job); a run with the runner needs the
	# address, and does not go on with a loopback ROOT_URL when it finds none.
	host=${ZR_FORGE_HOST:-}
	if [[ -z $host ]]; then
		if ((setup_only)); then
			host=127.0.0.1
		else
			host=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
			[[ -n $host ]] || { echo "forge-live: no route out, so no address for the instance; set ZR_FORGE_HOST" >&2 && exit 1; }
		fi
	fi
	url=http://$host:$port
	[[ $forge == gitea ]] || default_actions=$url
	lock=${ZR_FORGE_LOCK:-$HOME/.cache/zig-runner-locks/root-tests.lock}
	instance=zr-forge-live-$forge runner=zr-forge-live-runner-$forge store=zr-forge-live-store-$forge
	script_dir=$(cd "$(dirname "$0")" && pwd)
	out=${out:-$dir/run-$forge-$(date +%Y%m%d-%H%M%S)}

	if ((! setup_only)) && [[ ${ZR_FORGE_LOCKED:-} != 1 ]]; then
		mkdir -p "$(dirname "$lock")"
		ZR_FORGE_LOCKED=1 exec flock "$lock" "$0" --forge "$forge" --bin "$bin" --out "$out" --speed "$speed"
	fi
	((setup_only)) || [[ -x $bin ]] || { echo "no runner at $bin" >&2 && exit 1; }
	mkdir -p "$out" "$dir"
	chmod 700 "$dir"
	token_file=$dir/token-$forge reg_file=$dir/reg-token-$forge

	# shellcheck disable=SC2329 # run by the trap
	cleanup() {
		trap - EXIT INT TERM
		docker rm -f "$runner" "$instance" >/dev/null 2>&1 || true
		docker volume rm "$store" >/dev/null 2>&1 || true
		rm -f "$token_file" "$reg_file" "$dir/peek-token-$forge"
		[[ -z ${proxy_pid:-} ]] || kill "$proxy_pid" 2>/dev/null || true
	}
	trap cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	docker rm -f "$runner" "$instance" >/dev/null 2>&1 || true
	docker volume rm "$store" >/dev/null 2>&1 || true

	# The instance: its default actions URL is itself, so that a bare `owner/repo@ref`
	# resolves to the repositories made below.
	# Published on the host's own address, as most people run an instance in Docker: Docker's NAT
	# rewrites the destination, and the jobs' firewall rule (native/nft.zig) matches the address the
	# job dialled (`ct original`), so a job reaches it (docs/GITEA.md, "Reaching the instance").
	docker run -d --name "$instance" --memory=1g --oom-score-adj=800 -p "$host:$port:3000" \
		-e "${prefix}__security__INSTALL_LOCK=true" -e "${prefix}__actions__ENABLED=true" \
		-e "${prefix}__actions__DEFAULT_ACTIONS_URL=$default_actions" -e "${prefix}__server__ROOT_URL=$url/" \
		-e "${prefix}__server__DISABLE_SSH=true" "$image" >/dev/null
	for _ in $(seq 180); do
		curl -fsS -o /dev/null "$url/api/v1/version" 2>/dev/null && break
		sleep 1
	done
	curl -fsS -o /dev/null "$url/api/v1/version" || { docker logs "$instance" 2>&1 | tail -20 >&2 && exit 1; }
	# What the instance's version has: Forgejo answers several tasks a fetch from 14, id tokens and
	# a fetch's tasks again for its request key from 15.
	version=$(curl -fsS "$url/api/v1/version" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["version"])')
	major=${version%%.*}
	[[ $major =~ ^[0-9]+$ ]] || major=0
	batch=0 oidc=0 recover=0
	if [[ $forge == forgejo ]]; then
		((major >= 14)) && batch=1
		((major >= 15)) && oidc=1 recover=1
	fi
	workflows="actions env services artifacts features cache-save cache-restore cache-pr cache-check replay burst"
	((oidc)) && workflows+=" oidc"
	((recover)) && workflows+=" pick lost"
	((speed == 0)) || workflows=speed
	echo "forge-live: $forge $version: several tasks a fetch checked: $batch, OIDC checked: $oidc, a lost answer checked: $recover"
	docker exec -u git "$instance" "$cli" admin user create --admin --username zradmin --email zr@localhost \
		--password "$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')" --must-change-password=false >/dev/null
	umask 077
	docker exec -u git "$instance" "$cli" admin user generate-access-token --username zradmin --scopes all --raw >"$token_file"
	docker exec -u git "$instance" "$cli" actions generate-runner-token --scope zradmin | tail -n1 >"$reg_file"
	# The job pick's look (Forgejo 15 and later): a token that reads, and nothing more.
	((recover)) && docker exec -u git "$instance" "$cli" admin user generate-access-token --username zradmin \
		--token-name peek --scopes read:repository,read:user --raw >"$dir/peek-token-$forge"
	umask 022
	api() { curl -fsS -H "Authorization: token $(<"$token_file")" -H 'Content-Type: application/json' "$@"; }
	put() { # repository path text
		api -o /dev/null -X POST \
			-d "{\"content\":\"$(printf '%s' "$3" | base64 -w0)\",\"message\":\"m\",\"branch\":\"main\"}" \
			"$url/api/v1/repos/zradmin/$1/contents/$2"
	}
	for r in act main; do
		api -o /dev/null -X POST -d "{\"name\":\"$r\",\"auto_init\":true,\"default_branch\":\"main\"}" "$url/api/v1/user/repos"
	done
	# The scaler's look at the queue (`zig-runner scale`), with no runner yet: the burst's three jobs
	# must each ask for the machine of a rule with their label, and none for one of another's.
	queue_check() {
		printf 'live = true\nother = true\n' >"$dir/scale-rules-$forge"
		api -o /dev/null -X POST -d '{"ref":"main"}' "$url/api/v1/repos/zradmin/main/actions/workflows/burst.yml/dispatches"
		local scope said=""
		for scope in repo:zradmin/main user admin; do
			for _ in $(seq 30); do
				said=$(SCALE_PLATFORM=$forge SCALE_GITEA_URL=$url SCALE_GITEA_SCOPE=$scope SCALE_GITEA_API_TOKEN=$(<"$token_file") \
				SCALE_RULES_FILE=$dir/scale-rules-$forge "$bin" scale --once --dry-run 2>&1) || break
				! grep -q "kind=scale_start.*jobs=3 " <<<"$said" || break
				sleep 1
			done
			if ! grep -q "kind=scale_start rule=1 .*jobs=3 " <<<"$said" || grep -q "kind=scale_start rule=2" <<<"$said"; then
				echo "forge-live: $forge queue: the scaler did not see the burst's three jobs at $scope; it said:" >&2
				echo "$said" >&2
				exit 1
			fi
		done
		rm -f "$dir/scale-rules-$forge"
		echo "forge-live: $forge queue: the scaler sees the three waiting jobs"
	}
	# shellcheck source=/dev/null
	source "$script_dir/forge-live-workflows.sh"
	# shellcheck disable=SC2154 # defined by the file above
	put act action.yml "$act_action"
	put act sub/action.yml "$act_action"
	put main .gitea/actions/mine/action.yml "$act_action"
	api -o /dev/null -X POST -d '{"tag_name":"v1","target":"main"}' "$url/api/v1/repos/zradmin/act/tags"
	for w in $workflows; do
		put main ".gitea/workflows/$w.yml" "$(workflow "$w" "$url" "$port" "$prefix")"
	done
	api "$url/api/v1/repos/zradmin/main/contents/.gitea/workflows/${workflows%% *}.yml" >/dev/null
	((speed)) || [[ ! -x $bin ]] || queue_check
	if ((setup_only)); then
		echo "forge-live: $forge is up at $url, repositories and workflows made, registration token made"
		exit 0
	fi

	# What the privileged runner container sees: the runner, its script and the registration token,
	# and not the admin API token beside them.
	rdir=$dir/runner-$forge
	# The VM's own archive mirror, when its sources name one (a hosted runner's: azure.archive.ubuntu.com).
	apt_mirror=$(grep -hoE 'https?://[A-Za-z0-9.]*azure[.]archive[.]ubuntu[.]com/ubuntu/?' /etc/apt/sources.list /etc/apt/sources.list.d/* /etc/apt/apt-mirrors.txt 2>/dev/null | head -n 1 || true)
	echo "forge-live: container apt mirror: ${apt_mirror:-none named by the host sources (the image archive)}"
	mkdir -p "$rdir"
	cat >"$rdir/inner.sh" <<'IN'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
# A hosted VM has no IPv6 route and Ubuntu's archive answers its IPv6 addresses first: apt is held
# to IPv4, retries, and gives up on a silent server. The VM's own mirror (APT_MIRROR, what the host's
# sources name: Azure's) replaces archive.ubuntu.com and security.ubuntu.com in the container's.
mkdir -p /etc/apt/apt.conf.d
printf 'Acquire::ForceIPv4 "true";\nAcquire::Retries "5";\nAcquire::http::Timeout "20";\n' >/etc/apt/apt.conf.d/99zr-live
if [ -n "${APT_MIRROR:-}" ]; then
	for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apt/sources.list.d/*.list; do
		[ -f "$f" ] && sed -i -E "s#https?://[A-Za-z0-9.]*(archive|security)[.]ubuntu[.]com/ubuntu/?#$APT_MIRROR#g" "$f"
	done
fi
# Also in /out/apt-facts, which the host prints in the job log (runner.log is only its tail on failure).
say() {
	echo "$*"
	echo "$*" >>/out/apt-facts
}
say "forge-live: container apt: mirror ${APT_MIRROR:-none (the image archive)}, IPv4 only, 5 retries, 20 s timeout"
grep -hE '^(URIs:|deb )' /etc/apt/sources.list /etc/apt/sources.list.d/* 2>/dev/null | sed 's/^/forge-live: apt source: /' | tee -a /out/apt-facts || true
for h in archive.ubuntu.com security.ubuntu.com; do
	say "forge-live: $h resolves (IPv4) to: $(getent ahostsv4 "$h" | awk '{print $1}' | sort -u | tr '\n' ' ')"
done
apt_log=$(mktemp)
apt-get update -q >"$apt_log" 2>&1 && apt-get install -y -q nftables iproute2 util-linux procps ca-certificates git >>"$apt_log" 2>&1 || {
	say "forge-live: apt failed in the container; its output:"
	tail -n 40 "$apt_log" | tee -a /out/apt-facts
	exit 1
}
mkdir -p /sys/fs/cgroup/init
for p in $(</sys/fs/cgroup/cgroup.procs); do echo "$p" >/sys/fs/cgroup/init/cgroup.procs || true; done
echo "+cpu +memory +pids +io" >/sys/fs/cgroup/cgroup.subtree_control
mkdir -p /sys/fs/cgroup/zr.slice
nft add table ip filter
nft add chain ip filter FORWARD '{ type filter hook forward priority 0; policy drop; }'
mkdir -p /store/tmp /store/state /store/native
export TMPDIR=/store/tmp
# Three runners, for the burst: the runs before it come one at a time, so one runner takes each.
export RUNNER_PREWARM=false RUNNER_COUNT=3
# No Zig seed: no workflow here builds Zig, and each start of the runner would download the release
# (57 MB, from ziglang.org) before it fetched a task. A slow ziglang.org (173 s once) held the lost
# check's runner, started again, past the 180 s a run may go without moving (e2e.sh does the same).
export RUNNER_ZIG_SEED_VERSIONS=
# Pull requests too, for cache-pr: a fork's is run, in the untrusted scope (its head is the fork).
export RUNNER_TRUSTED_REFS='refs/heads/main,refs/pull/*' RUNNER_TRUSTED_EVENTS=workflow_dispatch,pull_request RUNNER_LABELS=live
export RUNNER_PLATFORM="$FORGE_PLATFORM" RUNNER_GITEA_URL="$FORGE_URL" RUNNER_GITEA_FETCH_INTERVAL=1
export RUNNER_GITEA_REGISTRATION_TOKEN="$(</live/reg-token)"
export RUNNER_STATE_DIR=/store/state RUNNER_NATIVE_STORE=/store/native RUNNER_NAME_PREFIX=live
export RUNNER_NATIVE_CGROUP=/sys/fs/cgroup/zr.slice RUNNER_HEALTH_IDLE_INTERVAL=2 RUNNER_HEALTH_INTERVAL=3600
/live/runner || echo "forge-live: the runner exited $?"
# The job pick's check: forge-live.sh leaves /out/pick-on and stops the runner, which starts again,
# registered as before, choosing its jobs by their handles (RUNNER_FORGEJO_JOB_PICK).
# With it a second machine, as a runner of its own (its state, store and name), picking from the
# same instance: the two know of each other (RUNNER_CLUSTER_PEERS), and the pick checks after
# the burst run again on both.
if [ -f /out/pick-on ]; then
	export RUNNER_FORGEJO_JOB_PICK=user RUNNER_FORGEJO_PEEK_TOKEN="$(</live/peek-token)" RUNNER_COUNT=1
	export RUNNER_CLUSTER_PEERS=live,peer RUNNER_CLUSTER_COLD_DELAY=2
	mkdir -p /store/state-peer /store/native-peer
	RUNNER_STATE_DIR=/store/state-peer RUNNER_NATIVE_STORE=/store/native-peer RUNNER_NAME_PREFIX=peer \
		/live/runner >>/out/runner-peer.log 2>&1 &
	peer=$!
	/live/runner >>/out/runner-pick.log 2>&1 || echo "forge-live: the picking runner exited $?" >>/out/runner-pick.log
	kill -TERM "$peer" 2>/dev/null || true
	wait "$peer" || true
	unset RUNNER_CLUSTER_PEERS RUNNER_CLUSTER_COLD_DELAY RUNNER_FORGEJO_JOB_PICK RUNNER_FORGEJO_PEEK_TOKEN
fi
# The lost-answer check: forge-live.sh leaves the proxy's address in /out/lost-url and stops the
# runner, which starts again through the proxy, as a runner of its own (one, its own state).
[ -f /out/lost-url ] || exit 0
RUNNER_GITEA_URL="$(</out/lost-url)"
export RUNNER_GITEA_URL RUNNER_COUNT=1 RUNNER_STATE_DIR=/store/state-lost RUNNER_NAME_PREFIX=lost
mkdir -p /store/state-lost
exec /live/runner >>/out/runner-lost.log 2>&1
IN
	chmod 755 "$rdir/inner.sh"
	cp "$bin" "$rdir/runner"
	cp "$reg_file" "$rdir/reg-token"
	[[ ! -f $dir/peek-token-$forge ]] || cp "$dir/peek-token-$forge" "$rdir/peek-token"
	# shellcheck disable=SC2064
	trap "rm -rf '$rdir'; cleanup" EXIT
	docker run -d --name "$runner" --privileged --network host --cgroupns private --memory 4g --memory-swap 4g \
		--oom-score-adj=800 -e FORGE_URL="$url" -e FORGE_PLATFORM="$forge" -e APT_MIRROR="$apt_mirror" -v "$rdir:/live:ro" -v "$out:/out" -v "$store:/store" \
		"$base" bash -c '/live/inner.sh >>/out/runner.log 2>&1' >/dev/null
	for _ in $(seq 360); do
		grep -aq "registered runner\|registered earlier" "$out/runner.log" 2>/dev/null && break
		sleep 1
	done
	# What the container's apt used (and, when it failed, said), in the job's log either way.
	cat "$out/apt-facts" >&2 2>/dev/null || true
	grep -aq "registered runner\|registered earlier" "$out/runner.log" || {
		echo "forge-live: the runner did not register; its log:" >&2
		tail -n 30 "$out/runner.log" >&2
		docker logs "$runner" 2>&1 | tail -n 20 >&2
		docker ps -a --filter "name=$runner" --format '{{.Status}}' >&2
		exit 1
	}

	failed=0
	latest() {
		api "$url/api/v1/repos/zradmin/main/actions/runs?limit=1" | python3 -I -c 'import json,sys; r=json.load(sys.stdin)["workflow_runs"]; print(max([x["id"] for x in r], default=0))'
	}
	# Waits for the run after `before` that `start` (a command) starts, and checks it ends `want`.
	run_one() { # name want before start...
		local w=$1 want=$2 before=$3 rid=0 state="" seen="" quiet=0 waited=0 now
		shift 3
		"$@"
		for _ in $(seq 60); do
			rid=$(latest)
			((rid > before)) && break
			sleep 1
		done
		((rid > before)) || { echo "forge-live: $w: no run appeared" >&2 && failed=1 && return; }
		# Gitea says `completed` and the conclusion; Forgejo, the conclusion as the status.
		# Waited for while it moves, not for a fixed time: a run on a slow or busy machine takes
		# longer, but one that is stuck stops changing. Progress is the run's state changing or
		# the runner logging anything but its health lines (said every 2 s, job or not); 180 s
		# with neither is a stuck run, and 15 minutes is the most any of these runs may take.
		while ((quiet < 180 && waited < 900)); do
			state=$(api "$url/api/v1/repos/zradmin/main/actions/runs/$rid" | python3 -I -c 'import json,sys; r=json.load(sys.stdin); s=r["status"]; print((r.get("conclusion") or "") if s == "completed" else s)')
			case $state in success | failure | cancelled | skipped) break ;; esac
			# Both runners' logs: the one started again through the proxy writes its own.
			now="$state $({ cat "$out/runner.log" "$out/runner-pick.log" "$out/runner-lost.log" 2>/dev/null || true; } | grep -avc 'health:' || true)"
			if [[ $now != "$seen" ]]; then seen=$now quiet=0; else ((quiet += 2)); fi
			sleep 2
			((waited += 2))
		done
		((quiet < 180)) || echo "forge-live: $w: nothing moved for ${quiet} s (state ${state:-none})" >&2
		((waited < 900)) || echo "forge-live: $w: still ${state:-unknown} after ${waited} s" >&2
		echo "forge-live: $forge $w: ${state:-no result} (wanted $want)"
		[[ $state == "$want" ]] || failed=1
	}
	dispatch() { # workflow [inputs, as JSON]
		local inputs=${2:-'{}'}
		api -o /dev/null -X POST -d "{\"ref\":\"main\",\"inputs\":$inputs}" "$url/api/v1/repos/zradmin/main/actions/workflows/$1.yml/dispatches"
	}
	# A fork's pull request: the repository forked into an organization, a commit there, and the
	# pull request opened from it (by the repository's owner, so no approval is waited for).
	fork_pr() {
		api -o /dev/null -X POST -d '{"username":"zrfork"}' "$url/api/v1/orgs"
		api -o /dev/null -X POST -d '{"organization":"zrfork"}' "$url/api/v1/repos/zradmin/main/forks"
		for _ in $(seq 30); do
			api -o /dev/null "$url/api/v1/repos/zrfork/main/contents/.gitea/workflows/cache-pr.yml" 2>/dev/null && break
			sleep 1
		done
		api -o /dev/null -X POST -d "{\"content\":\"$(printf fork | base64 -w0)\",\"message\":\"m\",\"branch\":\"main\"}" \
			"$url/api/v1/repos/zrfork/main/contents/fork.txt"
		api -o /dev/null -X POST -d '{"head":"zrfork:main","base":"main","title":"from a fork"}' "$url/api/v1/repos/zradmin/main/pulls"
	}
	if ((speed)); then
		for ((n = 0; n < speed; n++)); do
			run_one speed success "$(latest)" dispatch speed "{\"n\":\"$n-$RANDOM\"}"
		done
		((failed == 0)) || tail -n 80 "$out/runner.log" >&2
		exit "$failed"
	fi
	for w in actions env services artifacts features cache-save cache-restore; do
		want=success
		[[ $w == features ]] && want=failure # its last step fails on purpose
		run_one "$w" "$want" "$(latest)" dispatch "$w"
	done
	run_one cache-pr success "$(latest)" fork_pr
	run_one cache-check success "$(latest)" dispatch cache-check
	run_one replay success "$(latest)" dispatch replay '{"again":"no"}'
	run_one replay success "$(latest)" dispatch replay '{"again":"yes"}'
	run_one burst success "$(latest)" dispatch burst
	if ((batch)) && ! grep -aqE "the instance sent [23] tasks for [23] runner" "$out/runner.log"; then
		echo "forge-live: $forge burst: the three jobs did not come in one fetch (taskCapacity)" >&2
		failed=1
	fi
	if ((oidc)); then run_one oidc success "$(latest)" dispatch oidc; fi
	if ((recover)); then
		# The runner again, choosing its jobs: a job taken by its handle.
		touch "$out/pick-on"
		docker exec "$runner" pkill -TERM -x runner || true
		for _ in $(seq 60); do
			grep -aq "registered earlier\|registered runner" "$out/runner-pick.log" 2>/dev/null && break
			sleep 1
		done
		run_one pick success "$(latest)" dispatch pick
		# By either machine: the peer polls from its own start on, and the job is cold on both, so
		# whichever looks first once the cold delay is over takes it.
		if ! cat "$out/runner-pick.log" "$out/runner-peer.log" 2>/dev/null | grep -aE "picked job '[^']+' \(job [0-9]+\) by its handle" >/dev/null; then
			for l in pick peer; do
				echo "forge-live: $forge pick: no job was taken by its handle; the $l runner's log:" >&2
				tail -n 40 "$out/runner-$l.log" >&2 2>/dev/null || true
			done
			failed=1
		fi
		# A look that fails falls back without failing the run, so it is checked here.
		if grep -aq "kind=forgejo_job_pick_failed" "$out/runner-pick.log" 2>/dev/null; then
			echo "forge-live: $forge pick: looking at the waiting jobs failed" >&2
			failed=1
		fi
		# Both machines, as a cluster: the burst's three jobs, each taken by its handle by one of
		# them. Which takes how many is the instance's timing, so it is said, not checked.
		for _ in $(seq 60); do
			grep -aq "registered runner\|registered earlier" "$out/runner-peer.log" 2>/dev/null && break
			sleep 1
		done
		run_one cluster success "$(latest)" dispatch burst
		for l in pick peer; do
			if ! grep -aq "forgejo job pick: one of 2 machines" "$out/runner-$l.log" 2>/dev/null; then
				echo "forge-live: $forge cluster: the $l runner did not pick as one of two machines" >&2
				failed=1
			fi
			if grep -aq "kind=forgejo_job_pick_failed" "$out/runner-$l.log" 2>/dev/null; then
				echo "forge-live: $forge cluster: the $l runner's look at the waiting jobs failed" >&2
				failed=1
			fi
		done
		takes=$(cat "$out/runner-pick.log" "$out/runner-peer.log" 2>/dev/null | grep -acE "picked job '[^']+' \(job [0-9]+\) by its handle" || true)
		raced=$(cat "$out/runner-pick.log" "$out/runner-peer.log" 2>/dev/null | grep -ac "was taken by another runner before this one" || true)
		echo "forge-live: $forge cluster: $takes job(s) taken by their handles, $raced race(s) lost;" \
			"live: $(grep -ac "picked job" "$out/runner-pick.log" || true), peer: $(grep -ac "picked job" "$out/runner-peer.log" || true)"
		grep -aE "forgejo job pick|picked job|forgejo_job_pick|taken by another runner" "$out/runner-pick.log" "$out/runner-peer.log" 2>/dev/null || true
		# The proxy runs here, on the address the runner's container (the host's network) dials.
		lost_port=$((port + 1))
		python3 -I "$script_dir/forge-live-proxy.py" "$host" "$lost_port" "$host" "$port" "$out/proxy.log" &
		proxy_pid=$!
		for _ in $(seq 30); do
			grep -q "proxy: up" "$out/proxy.log" 2>/dev/null && break
			sleep 1
		done
		echo "http://$host:$lost_port" >"$out/lost-url"
		rm -f "$out/pick-on"
		docker exec "$runner" pkill -TERM -x runner || true
		for _ in $(seq 60); do
			grep -aq "registered runner" "$out/runner-lost.log" 2>/dev/null && break
			sleep 1
		done
		if grep -aq "registered runner" "$out/runner-lost.log" 2>/dev/null; then
			run_one lost success "$(latest)" dispatch lost
			if ! grep -q "proxy: lost an answer of" "$out/proxy.log"; then
				echo "forge-live: $forge lost: the proxy lost no answer, so nothing was checked" >&2
				failed=1
			elif ! grep -qE "FetchTask 200, [1-9][0-9]* task\(s\); the lost answer's key: yes" "$out/proxy.log"; then
				echo "forge-live: $forge lost: no fetch with the lost answer's key was answered its task" >&2
				failed=1
			fi
			cat "$out/proxy.log"
		else
			echo "forge-live: $forge lost: the runner did not start again through the proxy; its log:" >&2
			tail -n 30 "$out/runner-lost.log" >&2 2>/dev/null || true
			failed=1
		fi
	fi
	cp "$out/runner.log" "$out/runner.log.keep" 2>/dev/null || true
	if ((failed)); then
		echo "forge-live: a run did not end as it should; the runner's log:" >&2
		tail -n 80 "$out/runner.log" >&2
		# The runner started again through the proxy logs on its own (the container's root owns
		# runner.log, so the host cannot add to it).
		if [[ -s $out/runner-lost.log ]]; then
			echo "forge-live: the log of the runner started again through the proxy:" >&2
			tail -n 80 "$out/runner-lost.log" >&2
		fi
		exit 1
	fi
	echo "forge-live: $forge: all runs ended as they should"
}
main "$@"
