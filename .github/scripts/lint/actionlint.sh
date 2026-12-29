#!/usr/bin/env bash
# Lints the workflow files given, or all of them, with actionlint.
set -euo pipefail
exec go run github.com/rhysd/actionlint/cmd/actionlint@v1.7.12 "$@"
