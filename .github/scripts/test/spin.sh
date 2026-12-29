#!/usr/bin/env bash
# Checks the store's models with SPIN (proofs/README.md).
#
#   SPIN_JOBS, SPIN_MEM_MB    how many models at once, and the memory they share
set -euo pipefail
set -m

version="Spin Version 6.5.2 -- 6 December 2019"
here=$(cd "$(dirname "$0")/../../../proofs/spin" && pwd)
dir="${SPIN_DIR:-${RUNNER_TEMP:-/tmp}/spin}"
# shellcheck source=.github/scripts/test/spin-heartbeat.sh
source "$(dirname "$0")/spin-heartbeat.sh"

if [[ $(spin -V 2>&1) != "$version" ]]; then
	echo "spin -V says '$(spin -V 2>&1)', not '$version'" >&2
	exit 1
fi
python3 -I "$here/cfg.py" --check

build() { # NAME safety|liveness: the verifier, pan-KIND
	local name=$1 kind=$2
	if [[ $kind == safety ]]; then
		spin -o2 -a "$name.pml" >spin-safety.out 2>&1 &&
			gcc -O2 -w -DSAFETY -DNOREDUCE -DNOCLAIM -o pan-safety pan.c >gcc-safety.out 2>&1
	else
		spin -o2 -DLIVENESS -a "$name.pml" >spin-liveness.out 2>&1 &&
			gcc -O2 -w -DNOREDUCE -o pan-liveness pan.c >gcc-liveness.out 2>&1
	fi
}

live() { # PROPERTY: its report in pan-PROPERTY.out
	./pan-liveness -m1000000 -w"$hw" -a -f -N "$1" >"pan-$1.out" 2>&1 || true
}

table_bits() { # STATES: pan's -w
	local ns=$1 hw=22
	if [[ -n $ns ]]; then
		hw=19
		while ((hw < 26 && (1 << (hw - 1)) < ns)); do hw=$((hw + 1)); done
	fi
	echo "$hw"
}

cgroup_limits() { # sets cg_cpus and cg_mem
	local root=${SPIN_CGROUP_ROOT:-/sys/fs/cgroup} rel d f q p v cur c
	cg_cpus='' cg_mem=''
	rel=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null) || rel=''
	d="$root${rel%/}"
	while [[ -d $d ]]; do
		if [[ -r $d/cpu.max ]] && { read -r q p <"$d/cpu.max"; } 2>/dev/null &&
			[[ $q =~ ^[0-9]+$ && $p =~ ^[0-9]+$ ]] && ((p > 0)); then
			c=$((q / p))
			((c >= 1)) || c=1
			if [[ -z $cg_cpus ]] || ((c < cg_cpus)); then cg_cpus=$c; fi
		fi
		for f in memory.max memory.high; do
			{ read -r v <"$d/$f"; } 2>/dev/null || continue
			[[ $v =~ ^[0-9]+$ ]] || continue
			{ read -r cur <"$d/memory.current"; } 2>/dev/null || cur=0
			[[ $cur =~ ^[0-9]+$ ]] || cur=0
			c=$(((v - cur) / 1048576))
			((c >= 0)) || c=0
			if [[ -z $cg_mem ]] || ((c < cg_mem)); then cg_mem=$c; fi
		done
		[[ $d == "$root" ]] && break
		d=${d%/*}
	done
}

est_mb() {
	local ns bytes
	ns=$(sed -n 's/^ \* spin-states: \([0-9]*\).*/\1/p' "$here/$1.pml")
	case $1 in
	StoreLocking*) bytes=110 ;;
	*) bytes=175 ;; # StoreEviction measured about 170; a module not measured is taken at least that
	esac
	echo $((150 + (8 << $(table_bits "$ns")) / 1048576 + ${ns:-0} * bytes / 1048576))
}

plan_jobs() { # sets jobs and mem_mb
	local avail cpus mem
	cpus=$(nproc)
	cgroup_limits
	[[ -z $cg_cpus ]] || ((cg_cpus >= cpus)) || cpus=$cg_cpus
	mem=$(sed -n 's/^MemAvailable: *\([0-9]*\) kB/\1/p' /proc/meminfo)
	avail=''
	if [[ -n $mem ]]; then
		avail=$((mem / 1024))
	else
		echo "spin: no MemAvailable in /proc/meminfo; the memory limit is the cgroup's, if any" >&2
	fi
	if [[ -n $cg_mem ]] && { [[ -z $avail ]] || ((cg_mem < avail)); }; then avail=$cg_mem; fi
	mem_mb=-1 # not looked at
	if [[ -n $avail ]]; then mem_mb=$((avail * 70 / 100)); fi
	jobs=$cpus
	if [[ -n ${SPIN_MEM_MB:-} ]]; then mem_mb=$SPIN_MEM_MB; fi
	if [[ -n ${SPIN_JOBS:-} ]]; then
		jobs=$SPIN_JOBS
		mem_mb=-1
	fi
}

check_env() { # SPIN_JOBS and SPIN_MEM_MB are positive integers
	local v
	for v in SPIN_JOBS SPIN_MEM_MB; do
		if [[ -n ${!v:-} && ! ${!v} =~ ^[1-9][0-9]*$ ]]; then
			echo "spin: $v='${!v}' is not a positive decimal integer" >&2
			exit 1
		fi
	done
}

stored() { sed -n 's/^ *\([0-9]*\) states, stored.*/\1/p' "$1"; }
elapsed() { sed -n 's/^pan: elapsed time \(.*\)/\1/p' "$1"; }

check() { # NAME: its verdict in result
	local name=$1 w="$dir/$1" started=$SECONDS first want ltl p verdict ns hw
	rm -rf "${w:?}"
	mkdir -p "$w"
	cp "$here"/*.pml "$w"/
	cd "$w"
	echo "[$name] spin, gcc and pan started"
	first=$(head -n 1 "$name.pml")
	want=$(sed -n 's/.*must fail: \([A-Za-z]*\).*/\1/p' <<<"$first")
	ltl=$(sed -n 's/^ \* spin-ltl: \([A-Za-z ]*\).*/\1/p' "$name.pml")
	ns=$(sed -n 's/^ \* spin-states: \([0-9]*\).*/\1/p' "$name.pml")
	hw=$(table_bits "$ns")
	if [[ -n $want && " $ltl " == *" $want "* ]]; then
		if ! build "$name" liveness; then
			verdict="$name: spin -a or gcc failed"
		elif live "$want" && grep -qE '^pan:1: (acceptance cycle|claim violated)' "pan-$want.out"; then
			verdict="ok: fails $want ($(stored "pan-$want.out") states to the first violation)"
		else
			verdict="$name: SPIN did not fail $want"
		fi
	elif ! build "$name" safety; then
		verdict="$name: spin -a or gcc failed"
	else
		./pan-safety -m100000 -w"$hw" >pan.out 2>&1 || true
		if [[ -n $want ]]; then
			if grep -q "^pan:1: assertion violated $want " pan.out; then
				verdict="ok: fails with $want ($(stored pan.out) states to the first violation)"
			else
				verdict="$name: SPIN did not fail with $want"
			fi
		else
			want=$(sed -n 's/^ \* spin-states: \([0-9]*\).*/\1/p' "$name.pml")
			if ! grep -q 'errors: 0$' pan.out || grep -qE 'max search depth too small|violated|out of memory' pan.out; then
				verdict="$name: SPIN found an error, or did not finish"
			elif [[ $(stored pan.out) != "$want" ]]; then
				verdict="$name: $(stored pan.out) states, not the $want of its spin-states line: the model changed"
			else
				verdict="ok: holds, $(stored pan.out) states, $(elapsed pan.out)"
				if [[ -n $ltl ]] && ! build "$name" liveness; then
					verdict="$name: spin -a or gcc failed (LIVENESS)"
				fi
				for p in $ltl; do
					[[ $verdict == ok:* ]] || break
					live "$p"
					if ! grep -q 'errors: 0$' "pan-$p.out" ||
						grep -qE 'max search depth too small|violated|acceptance cycle|out of memory' "pan-$p.out"; then
						verdict="$name: SPIN found $p violated, or did not finish"
					else
						verdict+="; $p holds ($(stored "pan-$p.out") states with its claim, $(elapsed "pan-$p.out"))"
					fi
				done
			fi
		fi
	fi
	echo "$verdict" >result
	echo "[$name] ended after $((SECONDS - started)) s: $verdict"
	echo "$name" >>"$dir/finished"
}

names=()
for f in "$here"/*.pml; do
	f=$(basename "$f" .pml)
	[[ $f == *Model ]] || names+=("$f")
done
mapfile -t names < <(for n in "${names[@]}"; do
	printf '%s %s\n' "$(sed -n 's/^ \* spin-states: \([0-9]*\).*/\1/p' "$here/$n.pml")" "$n"
done | sort -k1,1nr | cut -d' ' -f2)
check_env
running=0
used=0
declare -A cost
mkdir -p "$dir"
exec 9>"$dir/lock" # one run at a time in a directory
if ! flock -n 9; then
	echo "spin: $dir is in use by another run; waiting for it"
	flock 9
fi
plan_jobs
: >"$dir/finished"
: >"$dir/workers"
heartbeat=
pids=()
trap 'spin_stop "$heartbeat" "${pids[@]}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# shellcheck disable=SC2329 # run by heartbeat_loop, by name
progress() {
	echo "spin: $SECONDS s, $(wc -l <"$dir/finished") of ${#names[@]} configurations finished"
}
heartbeat_loop "$$" "${SPIN_HEARTBEAT_S:-60}" "$dir/workers" progress &
heartbeat=$!
if ((mem_mb < 0)); then budget="its memory not looked at"; else budget="estimates within $mem_mb MB"; fi
echo "spin: ${#names[@]} configurations, $jobs at a time, $budget"
pending=("${names[@]}")
while ((${#pending[@]})); do
	pick=-1
	if ((running < jobs)); then
		for i in "${!pending[@]}"; do
			e=$(est_mb "${pending[$i]}")
			if ((running == 0 || mem_mb < 0 || used + e <= mem_mb)); then
				pick=$i
				break
			fi
		done
	fi
	if ((pick < 0)); then
		done_pid=''
		wait -n -p done_pid || true
		if [[ -n $done_pid && -n ${cost[$done_pid]:-} ]]; then
			used=$((used - cost[$done_pid]))
			unset "cost[$done_pid]"
			running=$((running - 1))
		fi
		continue
	fi
	n=${pending[$pick]}
	unset "pending[$pick]"
	pending=("${pending[@]}")
	(check "$n") &
	pids+=($!)
	cost[$!]=$e
	used=$((used + e))
	echo "$!" >>"$dir/workers"
	running=$((running + 1))
done
wait "${pids[@]}" || true
spin_stop "$heartbeat"
heartbeat=
pids=()

status=0
for n in "${names[@]}"; do
	r=$(cat "$dir/$n/result")
	echo "== $n: ${r#ok: }"
	if [[ $r != ok:* ]]; then
		cat "$dir/$n"/spin-*.out "$dir/$n"/gcc-*.out "$dir/$n"/pan*.out 2>/dev/null | tail -n 40
		status=1
	fi
done
exit "$status"
