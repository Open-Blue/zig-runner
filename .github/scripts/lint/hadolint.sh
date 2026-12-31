#!/usr/bin/env bash
# Lints the Dockerfiles. A finding that is meant: `# hadolint ignore=DLxxxx` above its instruction.
set -euo pipefail
cd "$(dirname "$0")/../../.."

version=2.15.1
case $(uname -m) in
x86_64) sum=c7187db94eeeeca956519a6af171adc31453941a1e777961f6e680f697c8c507 asset=hadolint-linux-x86_64 ;;
aarch64) sum=f6198ef8090f404dbb771abfee086eb8c48ac177f30da7fd3510aca35b344b5d asset=hadolint-linux-arm64 ;;
*)
	echo "no hadolint $version checksum for $(uname -m)" >&2
	exit 1
	;;
esac

dir="${RUNNER_TOOL_CACHE:-${RUNNER_TEMP:-/tmp}}/hadolint/$version"
bin="$dir/$asset"
verified() { echo "$sum  $bin" | sha256sum --check --quiet --status; }
if ! verified &>/dev/null; then
	mkdir -p "$dir"
	curl -fsSL -o "$bin.part" "https://github.com/hadolint/hadolint/releases/download/v$version/$asset"
	mv "$bin.part" "$bin"
	if ! verified; then
		echo "hadolint $version ($asset) does not match its pinned checksum" >&2
		rm -f "$bin"
		exit 1
	fi
fi
chmod +x "$bin"

mapfile -t dockerfiles < <(git ls-files ':(glob)**/Dockerfile' ':(glob)**/Dockerfile.*' ':(glob)**/*.Dockerfile' ':(exclude).github/tools/dockerfile_oracle')
"$bin" "${dockerfiles[@]}"
echo "hadolint: ${#dockerfiles[@]} Dockerfiles, no findings"
