#!/usr/bin/env bash
# pull-image.sh IMAGE@DIGEST...: pulls the first of the same image's addresses that answers, and prints it.
set -euo pipefail

for round in 1 2; do
	for image in "$@"; do
		if docker image inspect "$image" >/dev/null 2>&1 ||
			timeout -k 5 "${PULL_IMAGE_SECONDS:-120}" docker pull -q "$image" >/dev/null; then
			[[ $image == "$1" ]] || echo "::warning::$1 could not be pulled; using $image" >&2
			echo "$image"
			exit 0
		fi
		echo "pull-image: $image did not come (round $round of 2)" >&2
	done
	((round == 2)) || sleep 15
done
echo "pull-image: none of $# addresses gave the image: $*" >&2
exit 1
