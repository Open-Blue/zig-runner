#!/usr/bin/env bash
# `zig cc`, as the C compiler and linker of cargo's builds.
set -euo pipefail
args=()
for a in "$@"; do
	case $a in
	--target=* | --fix-cortex-a53-843419 | -Wl,--fix-cortex-a53-843419) ;;
	-Wl,/*.a) args+=("${a#-Wl,}") ;; # Zig's driver refuses an archive in -Wl
	*) args+=("$a") ;;
	esac
done
exec zig cc -target "${ZR_ZIG_TARGET:?}" "${args[@]}"
