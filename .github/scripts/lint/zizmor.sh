#!/usr/bin/env bash
# Runs zizmor, the workflow security linter, with the arguments given.
#
#   zizmor.sh --format github .github/workflows
set -euo pipefail
cd "$(dirname "$0")/../../.."

requirements=.github/zizmor-requirements.txt
venv=${ZIZMOR_VENV:-${RUNNER_TEMP:-${XDG_CACHE_HOME:-$HOME/.cache}}/zizmor-venv}
want=$(sha256sum <"$requirements")
if [[ ! -x $venv/bin/zizmor || $(cat "$venv/.requirements" 2>/dev/null) != "$want" ]]; then
	rm -rf "$venv"
	python3 -m venv "$venv"
	"$venv/bin/pip" install --quiet --disable-pip-version-check --require-hashes --only-binary=:all: \
		-r "$requirements"
	printf '%s\n' "$want" >"$venv/.requirements"
fi
exec "$venv/bin/zizmor" "$@"
