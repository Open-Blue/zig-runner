#!/usr/bin/env bash
# A release binary and its debug info, from one unstripped build: the binary stripped (no debug
# info and no symbols, as -fstrip leaves it), and the debug info alone, compressed. Both come from
# the one build because a -fstrip build is other code (Zig's standard library looks at
# `strip_debug_info`), which another build's debug info would not fit. The stripped binary is
# checked to load the same bytes at the same addresses as the unstripped one, so an address from it
# resolves in the debug info with addr2line (docs/OPERATIONS.md, "Reading a leak report").
#
# The binary names nothing of its debug info: no .gnu_debuglink, whose CRC is of the debug info,
# and that holds the paths the build ran in. So the binary is the same bytes whichever directory it
# was built in, as a -fstrip build is, and "Binaries (same as zig build)" compares it with a build
# from another checkout; the debug info is the release build's own, published beside it.
#
# With binutils (objcopy, readelf), for either architecture on either: `zig objcopy` (Zig 0.17)
# cannot strip an ELF file yet, and a distribution's objcopy knows only its own machine, so the
# files are read as plain little-endian ELF (`-I elf64-little`) and the ELF header's machine, which
# that writes as none, is put back from the build's.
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

# e_machine, two bytes at offset 18 of an ELF header, as the build wrote it.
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
