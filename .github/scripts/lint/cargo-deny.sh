#!/usr/bin/env bash
# Checks the Rust dependencies' licenses, advisories and sources (runner/rust/deny.toml).
set -euo pipefail
version=0.20.2
arch=$(uname -m)
case $arch in
x86_64) sum=9f12ed4c49936e09b48bf862b595cde2fe64fcbd9d74dfacac6131ca824c8d5f ;;
aarch64) sum=995c82be0defc7a025cae49a2aa2644ce8245c9a3318fc4103907c6a285e8c7d ;;
*)
	echo "no cargo-deny checksum for $arch" >&2
	exit 1
	;;
esac
dir=${RUNNER_TEMP:-/tmp}/cargo-deny-$version
mkdir -p "$dir"
curl -fsSL -o "$dir/cargo-deny.tar.gz" \
	"https://github.com/EmbarkStudios/cargo-deny/releases/download/$version/cargo-deny-$version-$arch-unknown-linux-musl.tar.gz"
echo "$sum  $dir/cargo-deny.tar.gz" | sha256sum --check --quiet --status || {
	echo "cargo-deny $version does not match its pinned checksum" >&2
	exit 1
}
tar -xzf "$dir/cargo-deny.tar.gz" -C "$dir" --strip-components=1 "cargo-deny-$version-$arch-unknown-linux-musl/cargo-deny"
cd "$(dirname "$0")/../../../runner/rust/zr-net"
if command -v rustup >/dev/null && default=$(rustup default 2>/dev/null) && [[ -n $default ]]; then
	export RUSTUP_TOOLCHAIN=${default%% *}
	echo "cargo-deny.sh: cargo metadata under the runner's default toolchain $RUSTUP_TOOLCHAIN ($(cargo --version)), not rust-toolchain.toml's"
else
	echo "cargo-deny.sh: no rustup default; cargo metadata under $(cargo --version 2>&1)"
fi
"$dir/cargo-deny" --manifest-path Cargo.toml --config ../deny.toml check
