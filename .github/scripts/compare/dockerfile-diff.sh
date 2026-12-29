#!/usr/bin/env bash
# The native Dockerfile builder against BuildKit: files and image config.
#
#   dockerfile-diff.sh [name filter]    needs Docker, Python 3 and (for the second half) sudo
set -euo pipefail
cd "$(dirname "$0")/../../.."

fixtures=runner/tools/dockerfile_oracle
only=${1:-}
work=${DOCKERFILE_ORACLE_DIR:-}
if [[ -z $work ]]; then
	work=$(mktemp -d)
	trap 'sudo rm -rf "$work"' EXIT
fi
mkdir -p "$work/bases" "$work/cases"
export DOCKER_BUILDKIT=1

addr_ip=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
mkdir -p "$work/www/dir"
head -c 3000 /dev/urandom >"$work/www/tool.bin"
echo "other file" >"$work/www/dir/other.txt"
python3 -u -m http.server 0 --bind "$addr_ip" --directory "$work/www" >"$work/www.log" 2>&1 &
server=$!
trap 'kill $server 2>/dev/null || true; [[ -n ${DOCKERFILE_ORACLE_DIR:-} ]] || sudo rm -rf "$work"' EXIT
for _ in $(seq 50); do
	port=$(sed -n 's/.*port \([0-9]*\).*/\1/p' "$work/www.log" | head -n 1)
	[[ -n $port ]] && break
	sleep 0.1
done
addr="$addr_ip:$port"

n=0
: >"$work/bases.txt"
while read -r ref; do
	[[ -n $ref ]] || continue
	n=$((n + 1))
	docker pull -q "$ref" >/dev/null
	printf 'FROM %s\n' "$ref" | docker build -q --output "type=tar,dest=$work/bases/$n.tar" - >/dev/null
	docker image inspect --format '{{json .}}' "$ref" >"$work/bases/$n.json"
	echo "$ref $n" >>"$work/bases.txt"
done <"$fixtures/bases.txt"

for dir in "$fixtures"/*/; do
	name=$(basename "$dir")
	[[ $name == *"$only"* ]] || continue
	rm -rf "${work:?}/cases/$name"
	cp -r "$dir" "$work/cases/$name"
	sed -i "s/@ADDR@/$addr/g" "$work/cases/$name/ctx/Dockerfile"
	tag="zr-dockerfile-oracle-$name"
	docker build -q --no-cache --output "type=tar,dest=$work/cases/$name/expected.tar" "$work/cases/$name/ctx" >/dev/null
	docker build -q --no-cache -t "$tag" "$work/cases/$name/ctx" >/dev/null
	docker image inspect --format '{{json .}}' "$tag" >"$work/cases/$name/expected.json"
	docker rmi -f "$tag" >/dev/null
done

if [[ ${PREPARE_ONLY:-} == 1 ]]; then
	echo "prepared in $work (the server on $addr stops with this script)"
	trap - EXIT
	exit 0
fi

cd runner
../.github/scripts/setup/allow-userns.sh
ZIG_RUNNER_DOCKERFILE_ORACLE="$work" ZIG_RUNNER_DOCKERFILE_ORACLE_ONLY="$only" \
	ZIG_RUNNER_REQUIRE_NATIVE=1 ZIG_TEST_NATIVE_AS_ROOT=1 ZIG_TEST_SHARDS=1 \
	ZIG_TEST_FILTER="oracle: the Dockerfile builder" ../.github/scripts/test/zig-test.sh
