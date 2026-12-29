#!/usr/bin/env bash
# `zig cc` for the host side of cargo's builds: build scripts and proc-macros.
set -euo pipefail
ZR_ZIG_TARGET=${ZR_ZIG_HOST_TARGET:?} exec "$(dirname "$0")/zig-cc.sh" "$@"
