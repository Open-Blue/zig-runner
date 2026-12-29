#!/usr/bin/env bash
# Runs a command and logs its memory peak.
#
#   memory-peak.sh PHASE -- COMMAND...
set -uo pipefail

phase=${1:?usage: memory-peak.sh PHASE -- COMMAND...}
shift
[[ ${1:-} == -- ]] || {
	echo "memory-peak.sh: missing -- before the command" >&2
	exit 2
}
shift
(($# > 0)) || {
	echo "memory-peak.sh: no command" >&2
	exit 2
}

report() {
	echo "memory-peak: phase=$phase peak_mb=$1 source=$2" >&2
}

file=
if [[ -n ${MEMORY_PEAK_FILE:-} ]]; then
	[[ $MEMORY_PEAK_FILE == none || ! -r $MEMORY_PEAK_FILE ]] || file=$MEMORY_PEAK_FILE
elif [[ -r /proc/self/cgroup ]]; then
	path=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null | head -n 1)
	if [[ -n $path && -r /sys/fs/cgroup$path/memory.peak ]]; then
		file=/sys/fs/cgroup$path/memory.peak
	fi
fi

if [[ -n $file ]] && command -v perl >/dev/null && { exec 3<>"$file"; } 2>/dev/null; then
	source=cgroup-total
	if echo reset >&3 2>/dev/null; then
		source=cgroup
	fi
	"$@"
	status=$?
	peak=$(perl -e 'sysseek(STDIN, 0, 0) or exit 1; sysread(STDIN, $b, 64); print $b' <&3 2>/dev/null | tr -d '[:space:]')
	exec 3>&-
	if [[ $peak =~ ^[0-9]+$ ]]; then
		report $((peak / 1048576)) "$source"
	else
		report unavailable none
	fi
	exit "$status"
fi

if [[ -x /usr/bin/time && -z ${MEMORY_PEAK_NO_TIME:-} ]]; then
	out=$(mktemp 2>/dev/null) || out=
	if [[ -n $out ]] && /usr/bin/time -f %M -o "$out" true 2>/dev/null; then
		/usr/bin/time -f %M -o "$out" "$@"
		status=$?
		kb=$(tail -n 1 "$out" 2>/dev/null)
		rm -f "$out"
		if [[ $kb =~ ^[0-9]+$ ]]; then
			report $((kb / 1024)) time
		else
			report unavailable none
		fi
		exit "$status"
	fi
	[[ -z $out ]] || rm -f "$out"
fi

if [[ -r /proc/self/status ]] && command -v awk >/dev/null; then
	out=$(mktemp 2>/dev/null) || out=
	if [[ -n $out ]]; then
		me=$$
		(
			skip=$BASHPID
			max=0
			while :; do
				sum=$(awk -v root="$me" -v skip="$skip" '
					/^Pid:/ { pid = $2 }
					/^PPid:/ { parent[pid] = $2 }
					/^VmRSS:/ { kb[pid] = $2 }
					END {
						for (p in parent) {
							q = p
							for (n = 0; n < 64 && q != "" && q != 0; n++) {
								if (q == skip) break
								if (q == root) { if (p != root) total += kb[p]; break }
								q = parent[q]
							}
						}
						print total + 0
					}' /proc/[0-9]*/status 2>/dev/null)
				if [[ $sum =~ ^[0-9]+$ ]] && ((sum > max)); then
					max=$sum
					echo "$max" >"$out"
				fi
				sleep 0.2
			done
		) &
		sampler=$!
		cmd=
		# shellcheck disable=SC2329 # run by the traps below
		stop() {
			kill "$sampler" 2>/dev/null
			wait "$sampler" 2>/dev/null
			rm -f "$out"
		}
		# shellcheck disable=SC2329 # run by the traps below
		forward() {
			[[ -z $cmd ]] || kill -s "$1" "$cmd" 2>/dev/null
			wait "$cmd" 2>/dev/null
			stop
			trap - EXIT
			exit "$2"
		}
		trap stop EXIT
		trap 'forward TERM 143' TERM
		trap 'forward INT 130' INT
		(
			trap - INT QUIT # bash has a background command ignore them, and a cancel would not reach it
			exec "$@"
		) <&0 &
		cmd=$!
		wait "$cmd"
		status=$?
		kill "$sampler" 2>/dev/null
		wait "$sampler" 2>/dev/null
		kb=$(tail -n 1 "$out" 2>/dev/null)
		rm -f "$out"
		if [[ $kb =~ ^[0-9]+$ ]] && ((kb > 0)); then
			report $((kb / 1024)) proc
		else
			report unavailable none
		fi
		exit "$status"
	fi
fi

"$@"
status=$?
report unavailable none
exit "$status"
