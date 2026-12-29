#!/usr/bin/env bash
# `zig ar`, as the archiver of cargo's builds.
set -euo pipefail
exec zig ar "$@"
