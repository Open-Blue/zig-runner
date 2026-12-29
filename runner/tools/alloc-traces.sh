#!/usr/bin/env bash
# What RUNNER_ALLOC_TRACE_FRAMES costs the runner in CPU (docs/BENCHMARKS.md, "Allocation stacks").
#
#   sudo tools/alloc-traces.sh BINARY OUT_DIR [ROUNDS]
set -euo pipefail
bin=${1:?usage: alloc-traces.sh BINARY OUT_DIR [ROUNDS]} out=${2:?usage: alloc-traces.sh BINARY OUT_DIR [ROUNDS]} rounds=${3:-5}
[[ -x $bin ]] || {
	echo "alloc-traces: $bin is not an executable runner binary" >&2
	exit 1
}
store=/var/tmp/zr-alloc-traces-store
mkdir -p "$out" "$store"
rm -f "$out"/*.failed
arch=$(uname -m)
case $arch in
x86_64) zig_sum=1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026 ;;
aarch64) zig_sum=9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8 ;;
*) echo "alloc-traces: no Zig checksum for $arch" >&2 && exit 1 ;;
esac

head='{"plan":{"planId":"alloc-traces"},"jobId":"alloc-traces",
 "contextData":{"github":{"t":2,"d":[{"k":"repository","v":"zr/measure"},{"k":"sha","v":"0123456789012345678901234567890123456789"},{"k":"ref","v":"refs/heads/main"},{"k":"ref_name","v":"main"},{"k":"event_name","v":"push"},{"k":"workflow_ref","v":"zr/measure/.github/workflows/m.yml@refs/heads/main"}]}},
 "resources":{"endpoints":[{"name":"SystemVssConnection","url":"https://pipelines.invalid/","authorization":{"parameters":{"AccessToken":"none"},"scheme":"OAuth"},"data":{}}]},
 "steps":['
step() { # id name script
	printf '{"type":"action","reference":{"type":"script"},"id":"%s","name":"%s","contextName":"%s","condition":"success()","inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":%s}}]}}' \
		"$1" "$2" "$1" "$(jq -Rs . <<<"$3")"
}
zig_job() { # nonce
	local setup run
	# shellcheck disable=SC2016 # $T and the rest expand in the job's step, not here
	setup='set -e; T=/opt/hostedtoolcache/zr-alloc-traces; if [ ! -x $T/zig/zig ]; then mkdir -p $T/zig; curl -fsSL -o z.tar.xz https://ziglang.org/download/0.17.0/zig-'"$arch"'-linux-0.17.0.tar.xz; echo "'"$zig_sum"'  z.tar.xz" | sha256sum -c; tar -xJf z.tar.xz -C $T/zig --strip-components=1; fi; if [ ! -d $T/proj ]; then mkdir -p $T/proj && cd $T/proj && $T/zig/zig init >/dev/null; fi; echo ready'
	run="set -e; # $1
T=/opt/hostedtoolcache/zr-alloc-traces; cp -r \$T/proj p && cd p && ZIG_LOCAL_CACHE_DIR=\$T/lcache ZIG_GLOBAL_CACHE_DIR=\$T/gcache \$T/zig/zig build test --summary all"
	printf '%s%s,%s]}' "$head" "$(step s1 Zig "$setup")" "$(step s2 'zig build test' "$run")"
}
burst_job() { # nonce
	local logs work
	logs="# $1
for i in \$(seq 1 20000); do echo \"test \$i/20000 the_test_name_\$i...OK\"; done"
	work="# $1
for i in \$(seq 1 200); do echo \"k\$i=v\$i\" >> \"\$GITHUB_ENV\"; echo \"o\$i=v\$i\" >> \"\$GITHUB_OUTPUT\"; done; echo '::group::g'; seq 1 2000; echo '::endgroup::'"
	printf '%s%s,%s,%s]}' "$head" "$(step s1 Logs "$logs")" "$(step s2 'Env and outputs' "$work")" "$(step s3 'More logs' "$logs")"
}

run_job() { # FRAMES JOB TAG: the job, its runner in a cgroup of its own
	local cg=/sys/fs/cgroup/zr-alloc-traces-$3
	mkdir "$cg"
	local TIMEFORMAT='%U %S %R'
	{ time sh -c 'echo $$ >"$0/cgroup.procs" && exec "$@"' "$cg" \
		env RUNNER_ALLOC_TRACE_FRAMES="$1" RUNNER_NATIVE_STORE="$store" RUNNER_TRUSTED_REFS=refs/heads/main \
		RUNNER_TRUSTED_EVENTS=push "$bin" --exec-job "$2" >"$out/$3.out" 2>&1 || true; } 2>"$out/$3.time"
	awk '$1 == "usage_usec" {print $2 / 1e6}' "$cg/cpu.stat" >"$out/$3.self"
	rmdir "$cg"
	grep -q '^job succeeded' "$out/$3.out" || {
		echo "$3: the job did not succeed" >&2
		: >"$out/$3.failed"
	}
}

self() { # TAG: the runner's own CPU seconds for one job, and its process tree's
	awk -v s="$(cat "$out/$1.self")" '{printf "%.3f %.3f\n", s, $1 + $2}' "$out/$1.time"
}

zig_job warm >"$out/zig-warm.json"
run_job 0 "$out/zig-warm.json" warmup
burst_job warm >"$out/burst-warm.json"
run_job 0 "$out/burst-warm.json" warmup-burst

for r in $(seq 1 "$rounds"); do
	for frames in 0 8; do
		n="$r-$frames-$RANDOM"
		zig_job "$n" >"$out/zig-$n.json"
		run_job "$frames" "$out/zig-$n.json" "zig-$frames-$r"
		for k in 1 2 3 4; do burst_job "$n-$k" >"$out/burst-$n-$k.json"; done
		for k in 1 2 3 4; do run_job "$frames" "$out/burst-$n-$k.json" "burst-$frames-$r-$k" & done
		wait
	done
done

if compgen -G "$out/*.failed" >/dev/null; then
	echo "alloc-traces: $(find "$out" -name "*.failed" | wc -l | tr -d " ") job(s) did not succeed; see $out/*.out" >&2
	exit 1
fi

for w in zig burst; do
	for frames in 0 8; do
		for f in "$out/$w-$frames-"*.time; do self "$(basename "$f" .time)"; done |
			awk -v w="$w" -v fr="$frames" '{s += $1; t += $2; n++} END {printf "%s frames=%s jobs=%d runner_self_s=%.3f total_s=%.3f per_job_self_s=%.4f\n", w, fr, n, s, t, s / n}'
	done
done
