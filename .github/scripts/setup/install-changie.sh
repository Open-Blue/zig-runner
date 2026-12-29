#!/usr/bin/env bash
# Installs changie, pinned here by version and checksum.
set -euo pipefail

version=1.26.0
sum=eab168c8287a6e91912e1c02e5260911232d945bfd3c89d8a0e1ace6bb7b6161

dir="${RUNNER_TEMP:-/tmp}/changie-$version"
tarball="$dir/changie.tar.gz"
mkdir -p "$dir"
curl -fsSL -o "$tarball" \
	"https://github.com/miniscruff/changie/releases/download/v$version/changie_${version}_linux_amd64.tar.gz"
if ! echo "$sum  $tarball" | sha256sum --check --quiet --status; then
	echo "changie $version does not match its pinned checksum: update it from the release's checksums.txt" >&2
	exit 1
fi
tar -xzf "$tarball" -C "$dir" changie
"$dir/changie" --version
echo "$dir" >>"${GITHUB_PATH:-/dev/null}"
