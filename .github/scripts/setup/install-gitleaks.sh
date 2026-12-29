#!/usr/bin/env bash
# Installs gitleaks, pinned here by version and checksum.
set -euo pipefail

version=8.30.1
sum=551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb

dir="${RUNNER_TEMP:-/tmp}/gitleaks-$version"
tarball="$dir/gitleaks.tar.gz"
mkdir -p "$dir"
curl -fsSL -o "$tarball" \
	"https://github.com/gitleaks/gitleaks/releases/download/v$version/gitleaks_${version}_linux_x64.tar.gz"
if ! echo "$sum  $tarball" | sha256sum --check --quiet --status; then
	echo "gitleaks $version does not match its pinned checksum: update it from the release's checksums file" >&2
	exit 1
fi
tar -xzf "$tarball" -C "$dir" gitleaks
"$dir/gitleaks" version
echo "$dir" >>"${GITHUB_PATH:-/dev/null}"
