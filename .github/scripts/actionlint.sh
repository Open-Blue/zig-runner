#!/usr/bin/env bash
# actionlint (https://github.com/rhysd/actionlint), at the one version CI's "Workflows" job and the
# hooks (.githooks/checks.sh) both run: the workflow files given, or every workflow with none.
# Go's module proxy and checksum database verify what this downloads.
set -euo pipefail
exec go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12 "$@"
