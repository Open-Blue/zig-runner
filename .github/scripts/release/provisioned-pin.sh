#!/usr/bin/env bash
# The provisioned default images: what they are made from, their tags and their pinned digests.
#
#   provisioned-pin.sh check           the registry has what the pin names; exits 75 if it cannot ask
#   provisioned-pin.sh fingerprints    what to build and how to tag it, as JSON
#   provisioned-pin.sh update          pins what the "provisioned image" workflow published
set -euo pipefail
cd "$(dirname "$0")/../../.."

pin_file=runner/src/steps/provisioned_pin.zig
registry=https://ghcr.io/v2/open-blue/zig-runner-base
label=dev.zig-runner.provision-fingerprint
accept='application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json'
variants=(24.04-root 24.04-runner 26.04-root 26.04-runner)

pin_of() { # VARIANT FIELD
	awk -v v="$1" -v f="$2" 'index($0, ".@\"" v "\" = ") {
		if (match($0, "\\." f " = \"[^\"]*\"")) { split(substr($0, RSTART, RLENGTH), part, "\""); print part[2] }
	}' "$pin_file"
}

bin=''
build_dir=''
cleanup() { [[ -z $build_dir ]] || rm -rf "$build_dir"; }
trap cleanup EXIT
runner_bin() {
	[[ -z $bin ]] || return 0
	if [[ -n ${ZIG_RUNNER_BIN:-} ]]; then
		bin=$ZIG_RUNNER_BIN
		return
	fi
	build_dir=$(mktemp -d)
	printf 'provisioned-pin' >"$build_dir/version"
	pushd runner >/dev/null
	# shellcheck source=.github/scripts/build/zig-modules.sh
	. ../.github/scripts/build/zig-modules.sh
	zig_modules "$build_dir" "$build_dir/version" -OReleaseSafe
	zig build-exe "${modules[@]}" --name runner -femit-bin="$build_dir/runner" >&2
	popd >/dev/null
	bin=$build_dir/runner
}

fingerprints() {
	runner_bin
	local out='{}' v base fp script
	for v in "${variants[@]}"; do
		read -r base fp < <("$bin" "--provisioned-image=$v")
		script=$("$bin" "--provision-script=$v")
		out=$(jq -c --arg v "$v" --arg base "$base" --arg fp "$fp" --arg script "$script" \
			'.[$v] = {base: $base, fingerprint: $fp, script: $script}' <<<"$out")
	done
	echo "$out"
}

get_token() {
	curl -fsS --retry 2 'https://ghcr.io/token?service=ghcr.io&scope=repository:open-blue/zig-runner-base:pull' |
		jq -r .token
}

token=''
fetch() { # KIND DIGEST OUT: a manifest or blob by digest, anonymously
	if [[ -z $token ]]; then
		token=$(get_token) || {
			echo "provisioned-pin: could not get an anonymous token from ghcr.io" >&2
			return 75
		}
	fi
	curl -fsSL --retry 2 -o "$3" -H "Authorization: Bearer $token" -H "Accept: $accept" "$registry/$1/$2" || {
		echo "provisioned-pin: could not fetch $registry/$1/$2" >&2
		return 75
	}
	if [[ sha256:$(sha256sum <"$3" | cut -d' ' -f1) != "$2" ]]; then
		echo "provisioned-pin: what ghcr.io returned for $2 does not hash to it" >&2
		return 1
	fi
}

check_variant() {
	local v=$1 fp digest
	fp=$(pin_of "$v" fingerprint)
	digest=$(pin_of "$v" digest)
	if [[ -z $digest ]]; then
		echo "provisioned-pin: $v: nothing pinned (jobs provision with apt-get)"
		return 0
	fi
	if [[ ! $digest =~ ^sha256:[a-f0-9]{64}$ || ! $fp =~ ^[a-f0-9]{12}$ ]]; then
		echo "provisioned-pin: $v: the pin is malformed ($fp, $digest)" >&2
		return 1
	fi
	local dir
	dir=$(mktemp -d)
	trap 'rm -rf "$dir"' RETURN
	fetch manifests "$digest" "$dir/index" || return
	if ! jq -e '.mediaType == "application/vnd.oci.image.index.v1+json"
		and ([.manifests[].platform | select(. != null) | "\(.os)/\(.architecture)"]
		     | (index("linux/amd64") != null and index("linux/arm64") != null))' "$dir/index" >/dev/null; then
		echo "provisioned-pin: $v: $digest is not an index listing linux/amd64 and linux/arm64" >&2
		return 1
	fi
	local arch m cfg got
	for arch in amd64 arm64; do
		m=$(jq -r --arg a "$arch" '.manifests[] | select(.platform.os == "linux" and .platform.architecture == $a) | .digest' "$dir/index" | head -n1)
		fetch manifests "$m" "$dir/manifest" || return
		cfg=$(jq -r .config.digest "$dir/manifest")
		fetch blobs "$cfg" "$dir/config" || return
		got=$(jq -r --arg l "$label" '.config.Labels[$l] // ""' "$dir/config")
		if [[ $got != "$fp-$v" ]]; then
			echo "provisioned-pin: $v: the $arch image says it is for '$got', the pin for '$fp-$v'" >&2
			return 1
		fi
	done
	echo "provisioned-pin: $v: $fp-$v@$digest, an index for linux/amd64 and linux/arm64, labelled for it"
}

update() {
	local plan v fp digest
	token=$(get_token) || {
		echo "provisioned-pin: could not get an anonymous token from ghcr.io" >&2
		return 75
	}
	runner_bin
	plan=$(fingerprints)
	for v in "${variants[@]}"; do
		fp=$(jq -r --arg v "$v" '.[$v].fingerprint' <<<"$plan")
		digest=$(curl -fsS --retry 2 -o /dev/null -D - -H "Authorization: Bearer $token" -H "Accept: $accept" \
			"$registry/manifests/$fp-$v" | tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }') || digest=''
		if [[ -z $digest ]]; then
			echo "provisioned-pin: no image $fp-$v on ghcr.io: run the 'provisioned image' workflow" \
				"(workflow_dispatch, on this branch) first" >&2
			return 1
		fi
		sed -i "s|^    \.@\"$v\" = .*|    .@\"$v\" = .{ .fingerprint = \"$fp\", .digest = \"$digest\" },|" "$pin_file"
		echo "provisioned-pin: $v: $fp-$v@$digest"
	done
	echo "provisioned-pin: written to $pin_file; run 'provisioned-pin.sh check' and commit it"
}

case ${1:-} in
fingerprints) fingerprints ;;
update) update ;;
check)
	for v in "${variants[@]}"; do
		status=0
		check_variant "$v" || status=$?
		((status == 0)) || exit "$status"
	done
	;;
*)
	echo "usage: provisioned-pin.sh check | fingerprints | update" >&2
	exit 2
	;;
esac
