#!/usr/bin/env bash
# Crashes the native store at every point of its disk writes, and checks what is left (proofs/README.md).
#
#   store-crash.sh build DIR     as anyone
#   store-crash.sh crash DIR     as root: every flush, write and mark of a log of the disk
#   store-crash.sh errors DIR    as root: a disk that fails writes
set -euo pipefail
cd "$(dirname "$0")/../../.."

fstests_urls=(
	https://git.kernel.org/pub/scm/fs/xfs/xfstests-dev.git
	https://kernel.googlesource.com/pub/scm/fs/xfs/xfstests-dev
	https://github.com/kdave/xfstests.git
)
fstests_rev=22348afe338c0f6d540c0d7ef0db749eaa51b218

build() {
	local out=$1
	mkdir -p "$out"
	git init -q "$out/fstests"
	local url fetched=false
	for url in "${fstests_urls[@]}"; do
		if GIT_TERMINAL_PROMPT=0 timeout -k 5 60 git -C "$out/fstests" -c http.lowSpeedLimit=1000 \
			-c http.lowSpeedTime=30 fetch -q --depth 1 "$url" "$fstests_rev"; then
			fetched=true
			break
		fi
		echo "store-crash: could not fetch xfstests $fstests_rev from $url; trying the next mirror" >&2
	done
	$fetched || {
		echo "store-crash: no mirror had xfstests $fstests_rev" >&2
		return 1
	}
	[[ $(git -C "$out/fstests" rev-parse FETCH_HEAD) == "$fstests_rev" ]] || {
		echo "store-crash: the fetched xfstests is not $fstests_rev" >&2
		return 1
	}
	git -C "$out/fstests" checkout -q FETCH_HEAD
	local src=$out/fstests/src/log-writes
	gcc -O2 -Wall -D_FILE_OFFSET_BITS=64 -o "$out/replay-log" "$src/replay-log.c" "$src/log-writes.c"

	# shellcheck source=.github/scripts/build/zig-modules.sh
	. .github/scripts/build/zig-modules.sh
	cd runner
	git describe --tags --always --dirty --abbrev=8 >"$out/version"
	zig_modules "$out" "$out/version"
	# shellcheck disable=SC2154 # zig_modules sets it
	zig test "${modules[@]}" --test-filter "native store crash" --test-no-exec -femit-bin="$out/test"
	require_tests "$out" "$out/test" "native store crash"
}

store_test() { # MODE ROOT ARG
	ZIG_TEST_STORE_CRASH="$1 $2 $work/scratch ${3:-}" "$work/test"
}

mkdev() { # NAME SIZE: a loop device on a new SIZE disk image with ext4 on it, in `dev`
	truncate -s "$2" "$work/$1.img"
	dev=$(losetup --find --show "$work/$1.img")
	loops+=("$dev")
	mkfs.ext4 -q -F -E lazy_itable_init=0,lazy_journal_init=0 "$dev"
	blockdev --flushbufs "$dev"
	sectors=$(blockdev --getsz "$dev")
}

loops=()
mapped=()
mounted=()
cleanup() {
	local m
	for ((i = ${#mounted[@]} - 1; i >= 0; i--)); do umount "${mounted[i]}" 2>/dev/null || true; done
	for m in "${mapped[@]}"; do dmsetup remove --retry "$m" 2>/dev/null || true; done
	for m in "${loops[@]}"; do losetup -d "$m" 2>/dev/null || true; done
}

mount_at() {
	mount -t ext4 "$@"
	mounted+=("${@: -1}")
}

need_target() { # NAME: fails naming the module this kernel lacks
	modprobe "$1" || {
		echo "::error title=Store crash::this kernel ($(uname -r)) has no $1: $(modprobe -n -v "$1" 2>&1 | tail -n 1)"
		exit 1
	}
}

crash() {
	need_target dm-log-writes
	local w=$work
	mkdir -p "$w/mnt" "$w/check" "$w/scratch"
	mkdev disk 128M
	local disk=$dev
	cp --sparse=always "$w/disk.img" "$w/base.img"
	truncate -s 1G "$w/log.img"
	local logdev
	logdev=$(losetup --find --show "$w/log.img")
	loops+=("$logdev")
	dmsetup create store-log --table "0 $sectors log-writes $disk $logdev"
	mapped+=(store-log)
	: >"$w/marks.txt"
	cat >"$w/mark" <<-EOF
		#!/bin/sh
		dmsetup message store-log 0 "mark \$1" && echo "\$1" >>$w/marks.txt
	EOF
	chmod +x "$w/mark"
	export ZIG_TEST_STORE_CRASH_MARK=$w/mark
	mount_at /dev/mapper/store-log "$w/mnt"
	"$w/mark" start
	mkdir "$w/mnt/w"
	local step
	for step in 1 2 3 4 5 6 7 8 9 10 11; do
		store_test write "$w/mnt/w" "$step" >"$w/step.log" 2>&1 || {
			cat "$w/step.log"
			echo "::error title=Store crash::step $step of the sequence failed"
			return 1
		}
		tail -n 1 "$w/step.log"
	done
	sync
	"$w/mark" synced
	"$w/mark" end
	umount "$w/mnt"
	dmsetup remove store-log
	mapped=()
	unset ZIG_TEST_STORE_CRASH_MARK

	cp --sparse=always "$w/base.img" "$w/point.img"
	local l
	l=$(losetup --find --show "$w/point.img")
	loops+=("$l")
	"$work/replay-log" --log "$w/log.img" --replay "$l" -vv >"$w/entries.txt"
	losetup -d "$l"
	awk -v marks="$w/marks.txt" '
		BEGIN { while ((getline line < marks) > 0) name[++n] = line; last = "none" }
		/^(replaying|skipping) [0-9]+@/ {
			split($2, at, "@")
			flags = $0
			sub(/.*flags 0x[0-9a-f]+\(/, "", flags)
			sub(/\)$/, "", flags)
			if (flags ~ /MARK/) {
				last = name[++seen]
				if (last == "end") exit
				print at[1] + 1, last, "mark"
			} else if (flags ~ /FLUSH|FUA/) {
				print at[1] + 1, last, (flags ~ /FUA/ ? "fua" : "flush")
			}
		}' "$w/entries.txt" >"$w/points.txt"
	local points
	points=$(wc -l <"$w/points.txt")
	echo "the log has $(grep -c '^replaying\|^skipping' "$w/entries.txt") entries, $points crash points: $(awk '{n[$3]++} END {for (k in n) printf "%d %s ", n[k], k}' "$w/points.txt")"
	((points >= 20)) || {
		echo "::error title=Store crash::only $points crash points; the log should hold far more"
		return 1
	}

	local limit mark kind bad=0 count=0 started=$SECONDS
	: >"$w/outcomes.txt"
	: >"$w/pending.txt"
	mkdir -p "$w/failures"
	while read -r limit mark kind; do
		count=$((count + 1))
		if ! point "$limit" "$mark" "$kind"; then bad=$((bad + 1)); fi
		if ((count % 25 == 0)); then
			echo "$count of $points crash points checked in $((SECONDS - started)) s, $bad failed"
		fi
	done <"$w/points.txt"
	echo "$count crash points in $((SECONDS - started)) s, $bad failed"
	echo "disks seen, by layers a hit found, directories published whole, volumes and dead trees (points):"
	sort "$w/outcomes.txt" | uniq -c | sed 's/^/  /'
	echo "the last mark each point had passed (points):"
	awk '{print $2}' "$w/points.txt" | sort | uniq -c | sed 's/^/  /'
	((bad == 0)) || {
		echo "::error title=Store crash::$bad of $count crash points failed the store's checks"
		return 1
	}
	echo "pending layers of the crashed boot on the disk, all refused (points):"
	sort "$w/pending.txt" | uniq -c | sed 's/^/  /'
	grep -q '^[1-9][0-9]* pending' "$w/pending.txt" || {
		echo "::error title=Store crash::no crash point fell between a job's report and its end's sync: no disk had a pending layer"
		return 1
	}
	grep -q ' [1-9][0-9]* dead$' "$w/outcomes.txt" || {
		echo "::error title=Store crash::no crash point fell inside an eviction: no disk had a dead tree"
		return 1
	}
	controls "$(tail -n 1 "$w/points.txt" | cut -d' ' -f1)"
}

point() { # LIMIT MARK KIND: the disk as it was after LIMIT entries of the log, mounted and checked
	local limit=$1 mark=$2 kind=$3 w=$work why=
	restore "$limit"
	if ! mount_point; then
		why="would not mount"
	elif ! store_test verify "$w/check/w" "$mark" >"$w/verify.log" 2>&1; then
		why="the store: $(grep -m 3 'VIOLATION\|error' "$w/verify.log" | tr '\n' ';')"
	fi
	umount "$w/check" 2>/dev/null || true
	if [[ -z $why ]] && ! e2fsck -fn "$point_dev" >"$w/fsck.log" 2>&1; then
		why="e2fsck: $(grep -m 3 -v '^$' "$w/fsck.log" | tr '\n' ';')"
	fi
	[[ -n $why ]] || grep -o '[0-9]* layers hit.*dead$' "$w/verify.log" >>"$w/outcomes.txt" || true
	[[ -n $why ]] || grep -o '[0-9]* pending layers' "$w/verify.log" >>"$w/pending.txt" || true
	losetup -d "$point_dev"
	if [[ -n $why ]]; then
		echo "FAIL after $limit entries ($kind, last mark $mark): $why"
		cp "$w/verify.log" "$w/failures/verify-$limit.log" 2>/dev/null || true
		return 1
	fi
}

restore() { # LIMIT: `point_dev` a loop device on the base disk with the first LIMIT entries replayed
	cp --sparse=always "$work/base.img" "$work/point.img"
	point_dev=$(losetup --find --show "$work/point.img")
	"$work/replay-log" --log "$work/log.img" --replay "$point_dev" --limit "$1"
}

mount_point() {
	mount -t ext4 "$point_dev" "$work/check"
}

controls() {
	local how
	for how in truncate flip halve undo tree pending; do
		restore "$1"
		mount_point
		store_test corrupt "$work/check/w" "$how" >/dev/null 2>&1
		if store_test verify "$work/check/w" synced >"$work/control.log" 2>&1; then
			umount "$work/check"
			losetup -d "$point_dev"
			echo "::error title=Store crash::the check passed a layer changed on purpose ($how)"
			return 1
		fi
		echo "control ($how): the check fails, as it must: $(grep -m 1 VIOLATION "$work/control.log")"
		umount "$work/check"
		losetup -d "$point_dev"
	done
}

errors() {
	need_target dm-flakey
	local w=$work arg failed=0
	mkdir -p "$w/mnt" "$w/scratch"
	for arg in small large cursor no-cursor settle; do
		echo "--- $arg"
		if ! error_case "$arg"; then
			failed=$((failed + 1))
			echo "::error title=Store crash::the write-error case $arg failed"
			dmesg | tail -n 30 || true
		fi
		cleanup
		loops=()
		mapped=()
		mounted=()
	done
	((failed == 0))
}

error_case() {
	local arg=$1 w=$work
	mkdev fail 64M
	local up="0 $sectors linear $dev 0"
	local down="0 $sectors flakey $dev 0 0 1 1 error_writes"
	dmsetup create store-fail --table "$up"
	mapped+=(store-fail)
	cat >"$w/flip" <<-EOF
		#!/bin/sh
		set -e
		if [ "\$1" = on ]; then t="$down"; else t="$up"; fi
		dmsetup suspend --nolockfs --noflush store-fail # no sync: it would write what the test needs written later
		dmsetup load store-fail --table "\$t"
		dmsetup resume store-fail
	EOF
	chmod +x "$w/flip"
	export ZIG_TEST_STORE_CRASH_FLIP=$w/flip
	mount_at -o commit=300 /dev/mapper/store-fail "$w/mnt" # no journal commit while the disk fails
	mkdir "$w/mnt/w"
	local rc=0
	store_test fail "$w/mnt/w" "$arg" >"$w/case.log" 2>&1 || rc=1
	grep 'native store crash' "$w/case.log" || true
	((rc == 0)) || cat "$w/case.log"
	unset ZIG_TEST_STORE_CRASH_FLIP
	umount "$w/mnt" || true
	mounted=()
	mount_at /dev/mapper/store-fail "$w/mnt"
	if [[ $arg != no-cursor ]]; then
		store_test absent "$w/mnt/w" "$arg" >"$w/case.log" 2>&1 || rc=1
		grep 'native store crash' "$w/case.log" || cat "$w/case.log"
	fi
	return "$rc"
}

keep() {
	mkdir -p "$work/keep"
	cp -r "$work/failures" "$work"/{points,marks,entries}.txt "$work/keep/" 2>/dev/null || true
	cp "$work"/*.log "$work/keep/" 2>/dev/null || true
	gzip -c "$work/base.img" >"$work/keep/base.img.gz" 2>/dev/null || true
	gzip -c "$work/log.img" >"$work/keep/log.img.gz" 2>/dev/null || true
	dmesg | tail -n 200 >"$work/keep/dmesg.txt" || true
}

cmd=${1:-}
work=${2:?usage: store-crash.sh build|crash|errors DIR}
mkdir -p "$work"
work=$(realpath "$work")
case $cmd in
build) build "$work" ;;
crash | errors)
	((EUID == 0)) || {
		echo "store-crash.sh $cmd needs root (sudo)" >&2
		exit 1
	}
	trap 'rc=$?; ((rc == 0)) || keep; cleanup' EXIT
	"$cmd"
	;;
*)
	echo "usage: store-crash.sh build|crash|errors DIR" >&2
	exit 1
	;;
esac
