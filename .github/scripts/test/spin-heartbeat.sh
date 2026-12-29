#!/usr/bin/env bash
# Sourced by spin.sh: ends its workers however it dies.

proc_start() {
	local s f
	{ s=$(<"/proc/$1/stat"); } 2>/dev/null || return 0
	s=${s##*) } # after the command name, which may hold spaces and parentheses
	read -ra f <<<"$s"
	echo "${f[19]:-}"
}

stop_groups() { # PGID...: TERM, then KILL
	local g i alive
	for g; do kill -TERM -- "-$g" 2>/dev/null || true; done
	wait "$@" 2>/dev/null || true
	for ((i = 0; i < 20; i++)); do
		alive=0
		for g; do ! kill -s 0 -- "-$g" 2>/dev/null || alive=1; done
		((alive)) || return 0
		sleep 0.1
	done
	for g; do kill -KILL -- "-$g" 2>/dev/null || true; done
	wait "$@" 2>/dev/null || true
}

spin_stop() { # HEARTBEAT_PID WORKER_PID...
	local heartbeat=$1
	shift
	[[ -z $heartbeat ]] || kill "$heartbeat" 2>/dev/null || true
	((! $#)) || stop_groups "$@"
}

heartbeat_loop() {
	local parent=$1 tick=$2 groups=$3 nap='' start g
	local -a left=()
	shift 3
	start=$(proc_start "$parent")
	trap 'kill "$nap" 2>/dev/null; exit 0' TERM
	while [[ -n $start && $(proc_start "$parent") == "$start" ]]; do
		sleep "$tick" &
		nap=$!
		wait "$nap" || true
		[[ $(proc_start "$parent") == "$start" ]] || break
		"$@"
	done
	trap - TERM
	if [[ -r $groups ]]; then
		while read -r g; do [[ -z $g ]] || left+=("$g"); done <"$groups"
		((! ${#left[@]})) || stop_groups "${left[@]}"
	fi
}
