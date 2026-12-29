#!/usr/bin/env bash
# The network library's libFuzzer targets.
#
#   zr-net-fuzz.sh build
#   zr-net-fuzz.sh run SECONDS      each target
set -euo pipefail

version=0.13.2
cd "$(dirname "$0")/../../../runner/rust/zr-net/fuzz"

# shellcheck source=.github/scripts/setup/install-rust-nightly.sh
. ../../../../.github/scripts/setup/install-rust-nightly.sh

tools=${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cargo-fuzz-$version
if [[ ! -x $tools/bin/cargo-fuzz ]]; then
	cargo install cargo-fuzz --version "$version" --locked --root "$tools" >&2
fi
export PATH=$tools/bin:$PATH

targets=(http_response request_spec ws_frames)

cargo fetch --locked

case ${1:-} in
build)
	cargo fuzz build
	;;
run)
	seconds=${2:?run needs the seconds each target runs}
	for t in "${targets[@]}"; do
		mkdir -p "corpus/$t"
		cargo fuzz run "$t" "corpus/$t" "seeds/$t" -- \
			-max_total_time="$seconds" -timeout=30 -rss_limit_mb=2048 -max_len=65536
	done
	;;
*)
	echo "usage: zr-net-fuzz.sh build | run SECONDS" >&2
	exit 2
	;;
esac
