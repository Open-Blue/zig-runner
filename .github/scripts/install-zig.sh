#!/usr/bin/env bash
# setup/install-zig.sh, at the path that workflows in other repositories run (runner-bench's e2e.yml).
exec "$(dirname "${BASH_SOURCE[0]}")/setup/install-zig.sh" "$@"
