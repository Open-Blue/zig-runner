#!/usr/bin/env bash
# The pinned nightly Rust, for ThreadSanitizer and fuzzing. Sourced: it sets RUST_NIGHTLY_HOME.
#
#   install-rust-nightly.sh     prints RUST_NIGHTLY_HOME
set -euo pipefail

rust_date=2026-11-10
rust_arch=${ZR_RUST_ARCH:-$(uname -m)}
case $rust_arch in
x86_64)
	rust_tree_sum=1fd8f1c16174bc3a2d7a85fed3b9b8062a37a990b23400063ee862964e28e869
	rust_sums=(
		cargo-nightly-x86_64-unknown-linux-gnu=b13b89ba39c5b472dc7457656f8bd72ad08f5c7d6f9bae8ba9fb82bc61059a7b
		rustc-nightly-x86_64-unknown-linux-gnu=4c34c8b44af403999f591758df471babc25b3996b546e82305fe882e9b31a3ee
		rust-std-nightly-x86_64-unknown-linux-gnu=4deaeefece150b68c57e0db83be5861c88fc4471f549726c7d56fe7b6577c85b
	)
	;;
aarch64)
	rust_tree_sum=4dcd4b8533f570dd811a5f137d0d059a47871eb509e197f5b720d66df8b1e8f1
	rust_sums=(
		cargo-nightly-aarch64-unknown-linux-gnu=0317e754aa7ea5c2f5fa10f2aef00007812fbd53290a9b449d164d06016550e4
		rustc-nightly-aarch64-unknown-linux-gnu=3684589e77c60bba13fe9fff825aa2143d0a45d9375caa29f4153b6a195a3ee0
		rust-std-nightly-aarch64-unknown-linux-gnu=0bbfe33850652cbfdf557c1d7d23ae9e86ad0d8272bc2ed30a16899b8faaef8d
	)
	;;
*)
	echo "no nightly Rust checksums for $rust_arch" >&2
	exit 1
	;;
esac
rust_sums+=(rust-src-nightly=cecf04d03254f8d42935eab3f1d8fa427b2135f9f9acd1f6d1c8860614571868)

rust_root=${RUNNER_TOOL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-rust}
rust_tool=$rust_root/rust-nightly/$rust_date
RUST_NIGHTLY_HOME=$rust_tool/$rust_arch
rust_digest() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }
rust_plain() { [[ -z $(find "$1" ! -type f ! -type d -print -quit 2>/dev/null) ]]; } # a link or a pipe would be in no digest
rust_how="reused $RUST_NIGHTLY_HOME, its files matching their digest"
if ! { [[ -x $RUST_NIGHTLY_HOME/bin/cargo ]] && rust_plain "$RUST_NIGHTLY_HOME" && [[ $(rust_digest "$RUST_NIGHTLY_HOME") == "$rust_tree_sum" ]]; }; then
	rust_work=$(mktemp -d)
	rust_how="unpacked into $RUST_NIGHTLY_HOME from checked tarballs"
	trap 'rm -rf "$rust_work"' EXIT
	for rust_entry in "${rust_sums[@]}"; do
		rust_file=${rust_entry%%=*} rust_sum=${rust_entry#*=}
		for rust_attempt in 1 2 3; do
			curl -fsSL --retry 3 -o "$rust_work/$rust_file.tar.xz" "https://static.rust-lang.org/dist/$rust_date/$rust_file.tar.xz" && break
			((rust_attempt < 3)) || exit 1
			sleep $((rust_attempt * 5))
		done
		echo "$rust_sum  $rust_work/$rust_file.tar.xz" | sha256sum -c --quiet - >&2
		tar -xJf "$rust_work/$rust_file.tar.xz" -C "$rust_work"
		"$rust_work/$rust_file/install.sh" --prefix=/rust --destdir="$rust_work/home" --disable-ldconfig >&2
		rm -rf "${rust_work:?}/$rust_file" "$rust_work/$rust_file.tar.xz"
	done
	sed -i "s|file:$rust_work/home|file:|" "$rust_work"/home/rust/lib/rustlib/manifest-*
	rm -f "$rust_work/home/rust/lib/rustlib/install.log" "$rust_work/home/rust/lib/rustlib/uninstall.sh"
	rust_got=$(rust_digest "$rust_work/home/rust")
	if [[ $rust_got != "$rust_tree_sum" ]]; then
		echo "Nightly Rust $rust_date for $rust_arch unpacked to files that hash to $rust_got, not $rust_tree_sum: update tree_sum" >&2
		exit 1
	fi
	mkdir -p "$rust_tool"
	rm -rf "$RUST_NIGHTLY_HOME"
	mv -T "$rust_work/home/rust" "$RUST_NIGHTLY_HOME"
fi
echo "install-rust-nightly.sh: nightly Rust $rust_date for $rust_arch: $rust_how" >&2
export RUST_NIGHTLY_HOME
export PATH=$RUST_NIGHTLY_HOME/bin:$PATH
if ! (return 0 2>/dev/null); then echo "$RUST_NIGHTLY_HOME"; fi
