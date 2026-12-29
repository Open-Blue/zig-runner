#!/usr/bin/env bash
# docs.sh [--fix] | docs.sh why PATH: checks the docs' map, writes its index, or lists a file's decisions
set -euo pipefail
cd "$(dirname "$0")/../../.."

requirements=.github/docs-requirements.txt
venv=${DOCS_VENV:-${RUNNER_TEMP:-${XDG_CACHE_HOME:-$HOME/.cache}}/zig-runner-docs-venv}
want=$(sha256sum <"$requirements")
if [[ ! -x $venv/bin/pyshacl || $(cat "$venv/.requirements" 2>/dev/null) != "$want" ]]; then
	python3 -m venv --clear "$venv"
	"$venv/bin/pip" install --quiet --disable-pip-version-check --require-hashes --only-binary=:all: \
		-r "$requirements"
	printf '%s\n' "$want" >"$venv/.requirements"
fi
exec "$venv/bin/python" .github/scripts/lint/docs.py "$@"
