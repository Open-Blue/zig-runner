#!/usr/bin/env bash
# Runs real open-source repositories' own CI workflows on the runner.
set -euo pipefail

labels_ours=ubuntu-latest,ubuntu-26.04,ubuntu-24.04,ubuntu-22.04,linux,self-hosted,x64

default_targets() {
	cat <<'EOF'
chalk https://github.com/chalk/chalk main.yml 96a79b9fd859b1d0b9e2d2a6ea53803262f22a7f
itsdangerous https://github.com/pallets/itsdangerous tests.yaml 672971d66a2ef9f85151e53283113f33d642dabd
chi https://github.com/go-chi/chi ci.yml 7a71d40988a63728d8a700c0667325ed29fd3933
anyhow https://github.com/dtolnay/anyhow ci.yml d31ea48146d747359f550c4df79914b9c75aeefe
gson https://github.com/google/gson build.yml e44a74aa314719656369f5f6773fe0d358f8a8cd
node-postgres https://github.com/brianc/node-postgres ci.yml 2a5850fb0db18f5e40a642bbb4a4743de412ab54 3600
pgmgr https://github.com/rnubel/pgmgr ci.yml 0475d5c8e4a8fc69d459b21f9693dd5d107a897f
whoami https://github.com/traefik/whoami ci.yml 1ce75d01b6978863647da42557a707a479da3a51
http-https-echo https://github.com/mendhak/docker-http-https-echo build.yml 184fd2ab87a9dfbac4d25f1260f6028df855aead
zig-clap https://github.com/Hejsil/zig-clap main.yml dd42665b94763d5b50c0e59fd7818a31ee365b7c
podinfo https://github.com/stefanprodan/podinfo test.yml 8c1149619c181dc757b1e2795cdc28b92fd976fd
EOF
}

main() {
	bin="" out="" repos="" only="" keep=0
	while (($#)); do
		case $1 in
		--bin) bin=$2 && shift 2 ;;
		--out) out=$2 && shift 2 ;;
		--repos) repos=$2 && shift 2 ;;
		--only) only=$2 && shift 2 ;;
		--keep) keep=1 && shift ;;
		*) echo "usage: compat-sweep.sh --bin PATH [--out DIR] [--repos FILE] [--only NAME[,NAME]] [--keep]" >&2 && exit 2 ;;
		esac
	done
	[[ -x $bin ]] || { echo "compat-sweep: no runner at '$bin' (--bin)" >&2 && exit 2; }
	bin=$(realpath "$bin")
	digest=sha256:8967bf9deaf3c5c4adae13519436dc1b20c646ac83fe37ae810c933a1045227d
	images=("gitea/gitea@$digest" "docker.gitea.com/gitea@$digest" "ghcr.io/go-gitea/gitea@$digest")
	[[ -z ${ZR_FORGE_IMAGE:-} ]] || images=("$ZR_FORGE_IMAGE")
	digest=sha256:2198e4c65076e9cb0b3d695219df667c0e3b0072da64ca3c2648aca17dcecaf5
	bases=("ubuntu:24.04@$digest" "mirror.gcr.io/library/ubuntu@$digest" "public.ecr.aws/docker/library/ubuntu@$digest")
	[[ -z ${ZR_FORGE_BASE:-} ]] || bases=("$ZR_FORGE_BASE")
	pull=$(cd "$(dirname "$0")" && pwd)/pull-image.sh
	port=${ZR_FORGE_PORT:-3399}
	host=${ZR_FORGE_HOST:-$(ip -4 route get 1.1.1.1 | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')}
	[[ -n $host ]] || { echo "compat-sweep: no address for the instance; set ZR_FORGE_HOST" >&2 && exit 1; }
	url=http://$host:$port
	lock=${ZR_SWEEP_LOCK:-/tmp/zr-test2-heavy.lock}
	mem=${ZR_SWEEP_MEMORY:-4g}
	quiet_max=${ZR_SWEEP_QUIET:-180} wait_max=${ZR_SWEEP_MAX:-2400}
	instance=zr-sweep-gitea runner=zr-sweep-runner store=zr-sweep-store
	dir=$HOME/.cache/zr-compat-sweep
	out=${out:-$dir/run-$(date +%Y%m%d-%H%M%S)}
	mkdir -p "$out" "$dir"
	chmod 700 "$dir"
	secrets=$(mktemp -d)
	rdir=$(mktemp -d)
	work=$(mktemp -d)

	# shellcheck disable=SC2329 # run by the trap
	cleanup() {
		trap - EXIT INT TERM
		if ((! keep)); then
			docker rm -f "$runner" "$instance" >/dev/null 2>&1 || true
			docker volume rm "$store" >/dev/null 2>&1 || true
		fi
		rm -rf "$secrets" "$rdir" "$work"
	}
	trap cleanup EXIT
	trap 'exit 130' INT
	trap 'exit 143' TERM
	echo "compat-sweep: waiting for $lock"
	[[ -e $lock ]] || : >"$lock"
	exec 9<"$lock"
	flock 9
	docker rm -f "$runner" "$instance" >/dev/null 2>&1 || true
	docker volume rm "$store" >/dev/null 2>&1 || true

	image=$("$pull" "${images[@]}")
	base=$("$pull" "${bases[@]}")
	docker run -d --name "$instance" --memory=1g --oom-score-adj=800 -p "$host:$port:3000" \
		-e GITEA__security__INSTALL_LOCK=true -e GITEA__actions__ENABLED=true \
		-e GITEA__server__ROOT_URL="$url/" -e GITEA__server__DISABLE_SSH=true \
		-e GITEA__repository__DEFAULT_PUSH_CREATE_PRIVATE=false "$image" >/dev/null
	for _ in $(seq 180); do
		curl -fsS -o /dev/null "$url/api/v1/version" 2>/dev/null && break
		sleep 1
	done
	curl -fsS "$url/api/v1/version" || { docker logs "$instance" 2>&1 | tail -20 >&2 && exit 1; }
	echo
	docker exec -u git "$instance" gitea admin user create --admin --username zradmin --email zr@localhost \
		--password "$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')" --must-change-password=false >/dev/null
	umask 077
	docker exec -u git "$instance" gitea admin user generate-access-token --username zradmin --scopes all --raw >"$secrets/token"
	docker exec -u git "$instance" gitea actions generate-runner-token --scope zradmin | tail -n1 >"$secrets/reg"
	umask 022

	cat >"$rdir/inner.sh" <<'IN'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
mkdir -p /etc/apt/apt.conf.d
printf 'Acquire::ForceIPv4 "true";\nAcquire::Retries "5";\nAcquire::http::Timeout "20";\n' >/etc/apt/apt.conf.d/99zr-live
apt-get update -q >/tmp/apt.log 2>&1 && apt-get install -y -q nftables iproute2 util-linux procps ca-certificates git >>/tmp/apt.log 2>&1 || {
	tail -n 40 /tmp/apt.log
	exit 1
}
touch /out/apt-done
mkdir -p /sys/fs/cgroup/init
for p in $(</sys/fs/cgroup/cgroup.procs); do echo "$p" >/sys/fs/cgroup/init/cgroup.procs || true; done
echo "+cpu +memory +pids +io" >/sys/fs/cgroup/cgroup.subtree_control
mkdir -p /sys/fs/cgroup/zr.slice
nft add table ip filter
nft add chain ip filter FORWARD '{ type filter hook forward priority 0; policy drop; }'
grep -q ' /proc/sys/fs/binfmt_misc ' /proc/mounts || mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
mkdir -p /store/tmp /store/state /store/native
export TMPDIR=/store/tmp
export RUNNER_PREWARM="$SWEEP_PREWARM" RUNNER_COUNT="$SWEEP_RUNNERS"
export RUNNER_TRUSTED_REFS="*" RUNNER_TRUSTED_EVENTS="$SWEEP_EVENTS"
export RUNNER_LABELS="$SWEEP_LABELS" RUNNER_NATIVE_DOCKER_API=true
export RUNNER_PLATFORM=gitea RUNNER_GITEA_URL="$FORGE_URL" RUNNER_GITEA_FETCH_INTERVAL=1
export RUNNER_GITEA_REGISTRATION_TOKEN="$(</live/reg-token)"
export RUNNER_STATE_DIR=/store/state RUNNER_NATIVE_STORE=/store/native RUNNER_NAME_PREFIX=sweep
export RUNNER_NATIVE_CGROUP=/sys/fs/cgroup/zr.slice RUNNER_HEALTH_IDLE_INTERVAL=2 RUNNER_HEALTH_INTERVAL=3600
[ -z "$SWEEP_JOB_MB" ] || export RUNNER_NATIVE_MEMORY_TOTAL_MB="$SWEEP_JOB_MB" RUNNER_NATIVE_MEMORY_MAX_MB="$SWEEP_JOB_MB"
exec /live/runner
IN
	chmod 755 "$rdir/inner.sh"
	cp "$bin" "$rdir/runner"
	cp "$secrets/reg" "$rdir/reg-token"
	"$bin" --version >"$out/runner-version" 2>&1 || true
	docker run -d --name "$runner" --privileged --network host --cgroupns private --memory "$mem" --memory-swap "$mem" \
		--oom-score-adj=800 -e FORGE_URL="$url" -e SWEEP_RUNNERS="${ZR_SWEEP_RUNNERS:-2}" -e SWEEP_LABELS="$labels_ours" \
		-e SWEEP_JOB_MB="${ZR_SWEEP_JOB_MB:-}" -e SWEEP_PREWARM="${ZR_SWEEP_PREWARM:-false}" -e SWEEP_EVENTS="${ZR_SWEEP_EVENTS:-push,workflow_dispatch}" \
		-v "$rdir:/live:ro" -v "$out:/out" -v "$store:/store" \
		"$base" bash -c '/live/inner.sh >>/out/runner.log 2>&1' >/dev/null
	for _ in $(seq 360); do
		grep -aq "registered runner\|registered earlier" "$out/runner.log" 2>/dev/null && break
		[[ $(docker inspect -f '{{.State.Running}}' "$runner") == true ]] || break
		sleep 1
	done
	grep -aq "registered runner\|registered earlier" "$out/runner.log" || {
		if [[ -e $out/apt-done ]]; then
			echo "compat-sweep: the runner did not register; its log:" >&2
		else
			echo "compat-sweep: apt did not install the container's packages, so no runner started; its log:" >&2
		fi
		tail -n 30 "$out/runner.log" >&2
		exit 1
	}
	if [[ ${ZR_SWEEP_PREWARM:-false} == true ]]; then
		for _ in $(seq 600); do
			grep -aq '^pre-warm: native store ready' "$out/runner.log" && break
			sleep 1
		done
		grep -a '^pre-warm: native store ready' "$out/runner.log" | cut -c1-200 || echo "compat-sweep: the pre-warm was not done in 600 s; starting beside it" >&2
	fi
	echo "compat-sweep: instance at $url, runner registered; results in $out"

	printf 'target\tcommit\tworkflow\tjob\tlabels\tresult\n' >"$out/summary.tsv"
	local targets
	if [[ -n $repos ]]; then targets=$(grep -v '^\s*#' "$repos" | grep .); else targets=$(default_targets); fi
	local target_max
	while read -r name src wfs pin most; do
		[[ -z $only || ",$only," == *",$name,"* ]] || continue
		target_max=$wait_max
		if [[ -n ${most:-} ]]; then
			[[ $most =~ ^[0-9]+$ ]] || { echo "compat-sweep: $name: MAX '$most' is not a number of seconds" >&2 && exit 2; }
			((most <= wait_max)) || target_max=$most
		fi
		(sweep_one "$name" "$src" "$wfs" "${pin:-}" "$url" "$secrets/token" "$out" "$work" "$quiet_max" "$target_max" "$labels_ours" </dev/null) ||
			echo "compat-sweep: $name: the sweep itself failed (see above)" >&2
		cat "$out/$name/summary.tsv" >>"$out/summary.tsv" 2>/dev/null || true
	done <<<"$targets"
	cp "$out/runner.log" "$out/runner.log.keep" 2>/dev/null || true
	echo "compat-sweep: done"
	column -t -s $'\t' "$out/summary.tsv"
}

api() {
	local t=$1
	shift
	curl -fsS -H "Authorization: token $(<"$t")" -H 'Content-Type: application/json' "$@"
}

pyj() { python3 -I -c "$1"; }

progress_lines() {
	grep -avc -e '^health:' -e 'path=/api/actions/runner\.v1\.RunnerService/' -e ': UpdateTask failed' "$1" 2>/dev/null || true
}

sweep_one() {
	local name=$1 src=$2 wfs=$3 pin=$4 url=$5 tok=$6 out=$7 work=$8 quiet_max=$9 wait_max=${10} ours=${11}
	local d=$out/$name repo=$work/$name from
	from=$(wc -l <"$out/runner.log")
	mkdir -p "$d/logs"
	echo "compat-sweep: $name: cloning $src"
	rm -rf "$repo"
	git clone -q --single-branch "$src" "$repo"
	local branch
	branch=$(git -C "$repo" rev-parse --abbrev-ref HEAD)
	[[ -z $pin ]] || git -C "$repo" reset -q --hard "$pin"
	local commit
	commit=$(git -C "$repo" rev-parse HEAD)
	echo "$commit" >"$d/commit"

	local keep=" ${wfs//,/ } " f prune=() kept=() first=HEAD
	for f in "$repo"/.github/workflows/*; do
		[[ -f $f ]] || continue
		if [[ $keep == *" $(basename "$f") "* ]]; then kept+=("$f"); else prune+=("$f"); fi
	done
	for f in .gitea/workflows .forgejo/workflows; do [[ ! -d $repo/$f ]] || prune+=("$repo/$f"); done
	((${#prune[@]})) || first=HEAD~1

	local r
	# shellcheck disable=SC2013 # each match is one owner/repo word
	for r in $(grep -ohE 'uses:[[:space:]]*["'"'"']?[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\.github/workflows/' "${kept[@]}" 2>/dev/null |
		sed -E 's/^uses:[[:space:]]*["'"'"']?//; s#/\.github/workflows/$##' | sort -u); do
		[[ $r != zradmin/* ]] || continue
		echo "compat-sweep: $name: mirroring $r (a reusable workflow's repository)"
		api "$tok" -o /dev/null -X POST -d "{\"username\":\"${r%%/*}\"}" "$url/api/v1/orgs" 2>/dev/null || true
		api "$tok" -o /dev/null -X POST -d "{\"name\":\"${r#*/}\"}" "$url/api/v1/orgs/${r%%/*}/repos" 2>/dev/null || true
		rm -rf "$work/mirror"
		git clone -q --bare "https://github.com/$r" "$work/mirror"
		git -C "$work/mirror" -c "http.extraHeader=Authorization: token $(<"$tok")" push -q "$url/$r.git" 'refs/heads/*:refs/heads/*' 'refs/tags/*:refs/tags/*' 2>&1 | grep -v '^remote:' || true
	done

	api "$tok" -o /dev/null -X DELETE "$url/api/v1/repos/zradmin/$name" 2>/dev/null || true
	api "$tok" -o /dev/null -X POST -d "{\"name\":\"$name\",\"default_branch\":\"$branch\"}" "$url/api/v1/user/repos"
	api "$tok" -o /dev/null -X PATCH -d '{"has_actions":false}' "$url/api/v1/repos/zradmin/$name"
	local push=(git -C "$repo" -c "http.extraHeader=Authorization: token $(<"$tok")" push -q "$url/zradmin/$name.git")
	"${push[@]}" "$first:refs/heads/$branch" 2>&1 | grep -v '^remote:' || true
	"${push[@]}" --tags 2>&1 | grep -v '^remote:' | tail -n 3 || true
	sleep 20
	api "$tok" -o /dev/null -X PATCH -d "{\"default_branch\":\"$branch\",\"has_actions\":true}" "$url/api/v1/repos/zradmin/$name"

	if ((${#prune[@]})); then
		git -C "$repo" rm -rq "${prune[@]}"
		git -C "$repo" -c user.name=compat-sweep -c user.email=sweep@localhost -c commit.gpgsign=false \
			commit -q -m "compat-sweep: keep only $wfs"
	fi
	"${push[@]}" "HEAD:refs/heads/$branch" 2>&1 | grep -v '^remote:' || true
	local head
	head=$(git -C "$repo" rev-parse HEAD)
	echo "compat-sweep: $name: pushed $commit (event commit $head) to $branch; waiting for its runs"

	local jobs_py='
import json, sys, urllib.request
url, tok, name, head = sys.argv[1:5]
def get(p):
    q = urllib.request.Request(url + "/api/v1/repos/zradmin/" + name + p, headers={"Authorization": "token " + tok})
    return json.load(urllib.request.urlopen(q))
runs = [r for r in (get("/actions/runs?limit=50").get("workflow_runs") or []) if r.get("head_sha") == head]
for r in sorted(runs, key=lambda r: r["id"]):
    wf = r.get("path", "").split("@")[0].split("/")[-1]
    for j in (get("/actions/runs/%d/jobs?limit=100" % r["id"]).get("jobs") or []):
        print("\t".join([str(j["id"]), wf, j.get("name", "").replace("\t", " "), ",".join(j.get("labels") or []), j.get("status") or "", j.get("conclusion") or ""]))
'
	local quiet=0 waited=0 seen="" now state="" lines
	while ((quiet < quiet_max && waited < wait_max)); do
		state=$(python3 -I -c "$jobs_py" "$url" "$(<"$tok")" "$name" "$head" 2>/dev/null || true)
		if [[ -n $state ]]; then
			lines=$(awk -F'\t' -v ours=",$ours," '
				{ n = split($4, l, ","); mine = 1; for (i = 1; i <= n; i++) if (index(ours, "," l[i] ",") == 0) mine = 0
				  if ($5 != "completed" && mine) pending++ }
				END { print pending + 0 }' <<<"$state")
			((lines > 0)) || break
		fi
		now="$state $(progress_lines "$out/runner.log")"
		if [[ $now != "$seen" ]]; then seen=$now quiet=0; else ((quiet += 5)); fi
		sleep 5
		((waited += 5))
	done
	local why=""
	((quiet < quiet_max)) || why="nothing moved for ${quiet} s"
	((waited < wait_max)) || why="still going after ${waited} s"
	[[ -z $why ]] || echo "compat-sweep: $name: $why" | tee "$d/stopped"
	printf '%s\n' "$state" >"$d/jobs.tsv"

	local id wf job labels status conclusion result
	: >"$d/summary.tsv"
	while IFS=$'\t' read -r id wf job labels status conclusion; do
		[[ -n $id ]] || continue
		result=${conclusion:-$status}
		if [[ $status != completed ]]; then
			case ",$labels," in *windows* | *macos* | *macOS* | *-arm,* | *arm64*) result="no-runner ($status)" ;; esac
		fi
		printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$name" "${commit:0:12}" "$wf" "$job" "$labels" "$result" >>"$d/summary.tsv"
		case $result in skipped | no-runner*) continue ;; esac
		api "$tok" "$url/api/v1/repos/zradmin/$name/actions/jobs/$id/logs" >"$d/logs/$id.log" 2>/dev/null || true
	done <<<"$state"
	tail -n +"$((from + 1))" "$out/runner.log" | grep -aiE 'not supported|unsupported|not native|refus|not implemented|fall(s)? back|cannot|panic' | grep -av 'Docker API: this job' >"$d/runner-notes.log" || true
	grep -aihE 'not supported|unsupported|not native|refus|not implemented|zig-runner' "$d"/logs/*.log | grep -av 'Docker API: this job' | sed -E 's/^[0-9TZ:.-]+ //' 2>/dev/null | sort | uniq -c | sort -rn | head -n 40 >"$d/job-notes.log" || true
	column -t -s $'\t' "$d/summary.tsv" || true
}

main "$@"
