#!/usr/bin/env bash
# Saves the service images that the native tests start.
set -euo pipefail

dir=${1:?usage: native-service-images.sh <dir> [rootless]}
mode=${2:-}
images=(
	"postgres:19-alpine@sha256:cac45fb483caee3668946088a1c0532db89d5285c28dbfeac889b4068296e06f"
	"redis:8-alpine@sha256:5af80107c1eeecb484a2269b80a26d12bfa6521787da4663bd9f19f60a163483"
)
as_root=()
if [[ $(id -u) != 0 && $mode != rootless ]]; then as_root=(sudo); fi

mkdir -p "$dir"
for pinned in "${images[@]}"; do
	tag=${pinned%@*}
	entry="$dir/${tag//\//+}"
	docker pull -q "$pinned" >/dev/null
	container=$(docker create "$pinned")
	"${as_root[@]}" mkdir -p "$entry/rootfs"
	docker export "$container" | "${as_root[@]}" tar -x -C "$entry/rootfs"
	docker rm -f "$container" >/dev/null
	docker image inspect --format '{{json .}}' "$pinned" | "${as_root[@]}" tee "$entry/config.json" >/dev/null
	echo "native-service-images: $tag in $entry"
done
