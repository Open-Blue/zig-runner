#!/usr/bin/env bash
# The network library's tests.
#
#   cargo-test.sh [tsan]    tsan: under ThreadSanitizer, with the pinned nightly
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
if [[ -n ${RUNNER_TEMP:-} && -z ${CARGO_HOME:-} ]]; then
	export CARGO_HOME=$RUNNER_TEMP/cargo-home
fi
echo "cargo-test.sh: rust cache: ${ZR_RUST_CACHE:-none (not CI, or a job without it)}" >&2
# shellcheck source=.github/scripts/build/zig-cc-env.sh
. "$here/../build/zig-cc-env.sh"
zig_cc_env "$(uname -m)-unknown-linux-gnu"
mode=${1:-}
case $mode in
"")
	# shellcheck source=.github/scripts/setup/install-rust.sh
	. "$here/../setup/install-rust.sh"
	if [[ $(command -v cargo) != "$RUST_HOME/bin/cargo" || $(command -v rustc) != "$RUST_HOME/bin/rustc" ]]; then
		echo "cargo-test.sh: cargo is $(command -v cargo) and rustc $(command -v rustc), not the ones in $RUST_HOME/bin" >&2
		exit 1
	fi
	echo "cargo-test.sh: testing with $(cargo --version) at $(command -v cargo), $(rustc --version) at $(command -v rustc), from install-rust.sh ($rust_how)" >&2
	cd "$here/../../../runner/rust/zr-net"
	export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$PWD/../target}
	cargo test --locked
	;;
tsan)
	# shellcheck source=.github/scripts/setup/install-rust-nightly.sh
	. "$here/../setup/install-rust-nightly.sh"
	triple=$(uname -m)-unknown-linux-gnu
	cd "$here/../../../runner/rust/zr-net"
	export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$PWD/../target}/tsan-test
	export RUSTFLAGS="${RUSTFLAGS:-} -Zsanitizer=thread"
	export CARGO_PROFILE_DEV_OPT_LEVEL=2
	tsan_supp=$(realpath ../../../.github/tsan.supp)
	export TSAN_OPTIONS="suppressions=$tsan_supp ${TSAN_OPTIONS:-}"
	cargo test --locked --lib --tests -Zbuild-std --target "$triple" -- --skip each_phase_is_measured_where_it_happens
	;;
*)
	echo "usage: cargo-test.sh [tsan]" >&2
	exit 1
	;;
esac
