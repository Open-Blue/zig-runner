#!/usr/bin/env bash
# Ubuntu's updates for the published default image, as a layer on the newest one.
set -euo pipefail
shopt -s inherit_errexit
cd "$(dirname "$0")/../../.."

image=${IMAGE:-ghcr.io/open-blue/zig-runner-base}

digest_of() { docker buildx imagetools inspect "$1" --format '{{json .Manifest}}' | jq -er .digest; }

platform_digest() {
	docker buildx imagetools inspect "$1" --raw |
		jq -er --arg a "$2" '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest'
}

pin() {
	local tag dir
	dir=$(mktemp -d)
	trap 'rm -rf "$dir"' RETURN
	tag=$(gh release view --json tagName --jq .tagName) || return 75
	gh api -H 'Accept: application/vnd.github.raw' \
		"repos/$GITHUB_REPOSITORY/contents/runner/src/steps/provisioned_pin.zig?ref=$tag" >"$dir/pins" || return 75
	PIN_FILE=$dir/pins .github/scripts/release/provisioned-pin.sh pin "$1"
}

signed_here() {
	gh attestation verify "oci://$image@$1" --repo "$GITHUB_REPOSITORY" \
		--signer-workflow "$GITHUB_REPOSITORY/.github/workflows/image-updates.yml" \
		--source-ref refs/heads/main --deny-self-hosted-runners >/dev/null
}

made_for() {
	docker buildx imagetools inspect "$image@$1" --format '{{json .Image}}' |
		jq -e --arg want "$2" 'length > 0 and all(.[]; .config.Labels["dev.zig-runner.provision-fingerprint"] == $want)' >/dev/null
}

base() {
	local pinned fingerprint digest answer errors
	pinned=$(pin "$1")
	read -r fingerprint digest <<<"$pinned"
	[[ $digest =~ ^sha256:[a-f0-9]{64}$ ]] || {
		echo "image-updates: the latest release pins no $1" >&2
		return 1
	}
	local current=$image:$fingerprint-$1-current
	errors=$(mktemp)
	if answer=$(digest_of "$current" 2>"$errors"); then
		digest=$answer
		signed_here "$digest" || {
			echo "image-updates: $current names $digest, which this workflow did not sign: look at who moved it, then delete the tag" >&2
			return 1
		}
	elif ! grep -q "not found" "$errors"; then
		echo "image-updates: could not ask for $current: $(<"$errors")" >&2
		return 75
	fi
	made_for "$digest" "$fingerprint-$1" || {
		echo "image-updates: $digest is not labelled as $fingerprint-$1" >&2
		return 1
	}
	echo "$fingerprint $digest"
}

packages() { docker run --rm "$1" dpkg-query -W; }

build() {
	local variant=$1 arch=$2 out=$3 newest base_digest from script suite=noble mirror before after
	newest=$(base "$variant")
	base_digest=${newest#* }
	from=$image@$(platform_digest "$image@$base_digest" "$arch")
	script=$(.github/scripts/release/provisioned-pin.sh fingerprints | jq -er --arg v "$variant" '.[$v].update')
	[[ $variant != 26.04-* ]] || suite=resolute
	mirror=$(.github/scripts/setup/apt.sh mirror-prefix "$arch" "$suite")
	[[ -z $mirror ]] || script=$mirror$script$(.github/scripts/setup/apt.sh mirror-suffix)
	local args=(--file runner/image-updates.Dockerfile --platform "linux/$arch" --provenance=false --sbom=false
		--build-arg "BASE=$from" --build-arg "SCRIPT=$script")
	local context
	context=$(mktemp -d)
	docker buildx build "${args[@]}" --load --tag updated "$context"
	mkdir -p "$out"
	echo "$base_digest" >"$out/$arch.base"
	before=$(packages "$from")
	after=$(packages updated)
	if [[ $before == "$after" ]]; then
		echo "image-updates: $variant on $arch: nothing to update"
		echo "${from#*@}" >"$out/$arch"
		return
	fi
	echo "image-updates: $variant on $arch:"
	diff <(echo "$before") <(echo "$after") || true
	[[ ${PUBLISH:-false} == true ]] || return 0
	docker buildx build "${args[@]}" --metadata-file "$context/pushed" --output \
		"type=image,name=$image,push-by-digest=true,name-canonical=true,push=true,oci-mediatypes=true,compression=zstd,compression-level=19" \
		"$context"
	jq -er '."containerimage.digest"' "$context/pushed" >"$out/$arch"
}

index() {
	local variant=$1 dir=$2 newest fingerprint base_digest arch same=true images=()
	newest=$(base "$variant")
	read -r fingerprint base_digest <<<"$newest"
	for arch in amd64 arm64; do
		[[ $(<"$dir/$arch.base") == "$base_digest" ]] || {
			echo "image-updates: $variant on $arch was built on $(<"$dir/$arch.base"), and the newest is now $base_digest" >&2
			return 1
		}
		images+=("$image@$(<"$dir/$arch")")
		[[ $(<"$dir/$arch") == "$(platform_digest "$image@$base_digest" "$arch")" ]] || same=false
	done
	if [[ $same == false ]]; then
		local tag="$image:$fingerprint-$variant-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
		docker buildx imagetools create --tag "$tag" "${images[@]}"
		base_digest=$(digest_of "$tag")
	fi
	printf '%s\n' "tag=$image:$fingerprint-$variant-current" "digest=$base_digest" >>"$GITHUB_OUTPUT"
}

move() {
	docker buildx imagetools create --tag "$1" "$image@$2"
	[[ $(digest_of "$1") == "$2" ]] || {
		echo "image-updates: $1 does not name $2, which is the image that was signed" >&2
		return 1
	}
}

case ${1:-} in
build) build "$2" "$3" "$4" ;;
index) index "$2" "$3" ;;
move) move "$2" "$3" ;;
*)
	echo "usage: image-updates.sh build VARIANT ARCH OUT | index VARIANT DIR | move TAG DIGEST" >&2
	exit 2
	;;
esac
