#!/usr/bin/env bash
# Splits an unstripped build into a stripped binary and its compressed debug info.
#
#   split-debug.sh <unstripped> <binary> <debug>
set -euo pipefail
full=${1:?usage: split-debug.sh UNSTRIPPED BINARY DEBUG}
bin=${2:?usage: split-debug.sh UNSTRIPPED BINARY DEBUG}
debug=${3:?usage: split-debug.sh UNSTRIPPED BINARY DEBUG}
for tool in objcopy readelf; do
	command -v "$tool" >/dev/null || {
		echo "split-debug: $tool (binutils) is not installed" >&2
		exit 1
	}
done

machine() { dd if="$full" of="$1" bs=1 skip=18 seek=18 count=2 conv=notrunc status=none; }

objcopy -I elf64-little --only-keep-debug --compress-debug-sections=zlib "$full" "$debug"
machine "$debug"
objcopy -I elf64-little --strip-all "$full" "$bin"
machine "$bin"

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
for f in "$debug" "$bin"; do
	if [[ $(readelf -h "$f" | grep Machine:) != "$(readelf -h "$full" | grep Machine:)" ]]; then
		echo "split-debug: $f is not for the machine $full is" >&2
		exit 1
	fi
done
objcopy -I elf64-little -O binary "$full" "$scratch/full.image"
objcopy -I elf64-little -O binary "$bin" "$scratch/stripped.image"
if ! cmp -s "$scratch/full.image" "$scratch/stripped.image" ||
	[[ $(readelf -lW "$full" | grep -A20 '^Program Headers') != "$(readelf -lW "$bin" | grep -A20 '^Program Headers')" ]]; then
	echo "split-debug: $bin loads other bytes than $full; its debug info would not fit it" >&2
	exit 1
fi
