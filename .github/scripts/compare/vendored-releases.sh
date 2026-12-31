#!/usr/bin/env bash
# The vendored zstd and zlib-ng (runner/vendor) against their projects' newest releases, which Dependabot does not follow.
set -euo pipefail
cd "$(dirname "$0")/../build"

behind=0
for source in "facebook/zstd:vendor-zstd.sh:version" "zlib-ng/zlib-ng:vendor-zlib-ng.sh:tag"; do
	IFS=: read -r repo script field <<<"$source"
	ours=$(sed -n "s/^$field=//p" "$script")
	newest=$(gh api "repos/$repo/releases/latest" --jq .tag_name) || exit 75
	if [[ -z $ours || -z $newest || $ours != "${newest#v}" ]]; then
		echo "::error title=vendored releases::$repo: ours ${ours:-not found}, newest ${newest:-not found}: https://github.com/$repo/releases"
		echo "Move \`$field\` in .github/scripts/build/$script and run it; it says what else to change"
		behind=1
	else
		echo "vendored-releases: $repo $ours is the newest"
	fi
done
exit "$behind"
