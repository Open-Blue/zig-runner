#!/usr/bin/env bash
# deploy/compose.yaml pins the newest release's image. `--update` writes that pin. Exits 75 if it cannot ask.
set -euo pipefail
cd "$(dirname "$0")/../../.."

file=deploy/compose.yaml image=open-blue/zig-runner
pinned=$(grep -oE "ghcr\.io/$image:[^}]+" "$file") || {
	echo "compose-pin: no ghcr.io/$image image in $file" >&2
	exit 1
}
tag=$(gh release view --repo "${GITHUB_REPOSITORY:-Open-Blue/zig-runner}" --json tagName --jq .tagName) || exit 75
token=$(curl -fsS --retry 2 "https://ghcr.io/token?scope=repository:$image:pull" | jq -r .token) || exit 75
digest=$(curl -fsSI --retry 2 -H "Authorization: Bearer $token" \
	-H 'Accept: application/vnd.oci.image.index.v1+json' "https://ghcr.io/v2/$image/manifests/$tag" |
	tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }') || exit 75
[[ $digest =~ ^sha256:[a-f0-9]{64}$ ]] || {
	echo "compose-pin: ghcr.io gave no digest for $tag" >&2
	exit 75
}
want=ghcr.io/$image:$tag@$digest

if [[ $pinned == "$want" ]]; then
	echo "compose-pin: $file has the newest release, $tag"
elif [[ ${1:-} == --update ]]; then
	text=$(<"$file")
	printf '%s\n' "${text/"$pinned"/"$want"}" >"$file"
	echo "compose-pin: $file now has $tag"
else
	echo "compose-pin: $file has $pinned, and the newest release is $want: run $0 --update" >&2
	exit 1
fi
