#!/usr/bin/env bash
# The network library (runner/rust/zr-net) as a static archive for one architecture.
#
#   build-zr-net.sh x86_64|aarch64 OUT.a [musl|gnu|tsan [DEPS]]    DEPS: a make file of what it read
set -euo pipefail
arch=${1:?usage: build-zr-net.sh ARCH OUT.a}
out=${2:?usage: build-zr-net.sh ARCH OUT.a}
[[ $out == /* ]] || out=$PWD/$out
here=$(cd "$(dirname "$0")" && pwd)
libc=${3:-musl}
deps=${4:-}
[[ -z $deps || $deps == /* ]] || deps=$PWD/$deps
case $libc in
musl | gnu | tsan) ;;
*)
	echo "build-zr-net.sh: musl, gnu or tsan, not $libc" >&2
	exit 1
	;;
esac
readonly arch out libc deps
echo "build-zr-net.sh: asked for $arch ($libc), out $out" >&2
if [[ $libc == tsan ]]; then
	rust_from="the pinned nightly (install-rust-nightly.sh)"
	# shellcheck source=.github/scripts/setup/install-rust-nightly.sh
	. "$here/../setup/install-rust-nightly.sh"
else
	# shellcheck source=.github/scripts/setup/install-rust.sh
	. "$here/../setup/install-rust.sh"
	rust_from="install-rust.sh ($rust_how)"
	if [[ $(command -v cargo) != "$RUST_HOME/bin/cargo" || $(command -v rustc) != "$RUST_HOME/bin/rustc" ]]; then
		echo "build-zr-net.sh: cargo is $(command -v cargo) and rustc $(command -v rustc), not the ones in $RUST_HOME/bin" >&2
		exit 1
	fi
fi
cd "$here/../../../runner/rust"
case $arch in
x86_64 | aarch64) ;;
*)
	echo "build-zr-net.sh: x86_64 or aarch64, not $arch" >&2
	exit 1
	;;
esac
triple=$arch-unknown-linux-${libc/tsan/gnu}
upper=$(tr a-z- A-Z_ <<<"$triple")
# shellcheck source=.github/scripts/build/zig-cc-env.sh
. "$here/zig-cc-env.sh"
zig_cc_env "$triple"
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$PWD/target}
echo "build-zr-net.sh: rust cache: ${ZR_RUST_CACHE:-none (not CI, or a job without it)}" >&2
echo "build-zr-net.sh: building $arch ($libc): cargo target $triple; $(cargo --version) at $(command -v cargo), $(rustc --version) at $(command -v rustc), from $rust_from, in $PWD; CARGO_TARGET_DIR $CARGO_TARGET_DIR" >&2
if [[ -n ${RUNNER_TEMP:-} && -z ${CARGO_HOME:-} ]] &&
	! awk -v p="$HOME/.cargo/registry" '$5 == p { found = 1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
	export CARGO_HOME=$RUNNER_TEMP/cargo-home
fi
cargo_release() { # offline first, when every crate is already here
	local cache=${CARGO_HOME:-$HOME/.cargo}/registry/cache log
	if compgen -G "$cache/*/*.crate" >/dev/null; then
		log=$(mktemp)
		if cargo build --release --frozen "$@" >"$log" 2>&1; then
			cat "$log" >&2
			rm -f "$log"
			return 0
		fi
		echo "build-zr-net.sh: not buildable offline, trying again with the network" >&2
		rm -f "$log"
	fi
	cargo build --release --locked "$@" >&2
}
if [[ $libc == tsan ]]; then
	export CARGO_TARGET_DIR=$CARGO_TARGET_DIR/tsan
	export RUSTFLAGS="${RUSTFLAGS:-} -Zsanitizer=thread"
	cargo_release --manifest-path zr-net/Cargo.toml --target "$triple" -Zbuild-std=std,panic_abort
else
	cargo_release --manifest-path zr-net/Cargo.toml --target "$triple"
fi
mkdir -p "$(dirname "$out")"
rm -f "$out"
ln "$CARGO_TARGET_DIR/$triple/release/libzr_net.a" "$out" 2>/dev/null ||
	cp -p "$CARGO_TARGET_DIR/$triple/release/libzr_net.a" "$out"
if [[ -n $deps ]]; then
	{
		cat "$CARGO_TARGET_DIR/$triple/release/libzr_net.d"
		printf '\n%s:' "${out// /\\ }"
		for input in "$PWD/zr-net/Cargo.toml" "$PWD/zr-net/Cargo.lock" \
			"$here"/{build-zr-net,zig-cc-env,zig-cc,zig-cc-host,zig-ar}.sh "$here"/../setup/{install-rust,install-rust-nightly}.sh; do
			input=$(realpath "$input")
			printf ' %s' "${input// /\\ }"
		done
		echo
	} >"$deps"
fi
case $arch in
x86_64) want=62 ;;
aarch64) want=183 ;;
esac
member=$("$here/zig-ar.sh" t "$out" | awk '/\.o$/ && !seen { print; seen = 1 }') # reads to the end: ar would die of SIGPIPE
if [[ -z $member ]]; then
	echo "build-zr-net.sh: $out has no object (.o) member to check its architecture by" >&2
	exit 1
fi
object=$(mktemp)
"$here/zig-ar.sh" p "$out" "$member" >"$object" || {
	rm -f "$object"
	exit 1
}
got=$(od -An -tu2 -j18 -N2 "$object" | tr -d ' ')
rm -f "$object"
if [[ $got != "$want" ]]; then
	echo "build-zr-net.sh: $out is not for $arch: $member has ELF machine $got, not $want" >&2
	exit 1
fi
echo "build-zr-net.sh: $out: for $arch (ELF machine $got in $member), $("$here/zig-ar.sh" t "$out" | wc -l) members, sha256 $(sha256sum "$out" | cut -d' ' -f1)" >&2
