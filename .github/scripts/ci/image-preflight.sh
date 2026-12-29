#!/usr/bin/env bash
# Says what the machine's image has, and fails naming every tool the job needs and it lacks.
#
#   image-preflight.sh TOOL...    `TOOL?` may be missing
set -uo pipefail

tool_version() { # TOOL: the first line of the tool's own version output
	case $1 in
	ip) ip -V 2>&1 ;;
	openssl) openssl version 2>&1 ;;
	docker) docker version --format 'client {{.Client.Version}}, server {{.Server.Version}}' 2>&1 ||
		docker --version 2>&1 ;;
	*) "$1" --version 2>&1 ;;
	esac | head -n 1
}

echo "preflight: image ${ImageOS:-unknown} ${ImageVersion:-unknown} (runner ${RUNNER_ENVIRONMENT:-unknown}, ${RUNNER_ARCH:-$(uname -m)})"
echo "preflight: kernel $(uname -r)"
echo "preflight: page size $(getconf PAGESIZE 2>/dev/null || echo unknown) bytes"
echo "preflight: cgroup filesystem $(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo missing) (cgroup2fs is v2)"

missing=()
for spec in "$@"; do
	tool=${spec%\?}
	optional=false
	[[ $spec == *'?' ]] && optional=true
	if path=$(command -v "$tool"); then
		echo "preflight: $tool $path: $(tool_version "$tool")"
	elif $optional; then
		echo "preflight: $tool not installed (optional)"
	else
		echo "preflight: $tool MISSING"
		missing+=("$tool")
	fi
done

if ((${#missing[@]} > 0)); then
	echo "::error title=Runner image lacks a tool::${missing[*]} not installed on this runner (image ${ImageOS:-unknown} ${ImageVersion:-unknown}); the tests that need it would fail naming themselves, not the image"
	echo "preflight: missing: ${missing[*]}" >&2
	exit 1
fi
echo "preflight: all required tools present"
