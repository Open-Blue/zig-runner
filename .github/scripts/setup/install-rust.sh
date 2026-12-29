#!/usr/bin/env bash
# The pinned Rust, in the tool cache. Sourced: it puts cargo on PATH.
#
#   . install-rust.sh    sets RUST_HOME and puts its bin on PATH; run, it prints RUST_HOME
set -euo pipefail

rust_version=1.99.1
rust_arch=${ZR_RUST_ARCH:-$(uname -m)}
case $rust_arch in
x86_64)
	rust_tree_sum=ddbc0eb9ae4347f627aacc9d09cee807e027c7327abbfc3d578fa177b8171a69
	rust_host_sums=(
		cargo-1.99.1-x86_64-unknown-linux-gnu=53f3521949404d595efb06a55c12c5658d4ed1c75566f33d3d514eaebe70bd8a
		rustc-1.99.1-x86_64-unknown-linux-gnu=2ff05ff9c08a90861e7f6e4065b40a8b87463b4576186fd613871c3e37f2091f
		rust-std-1.99.1-x86_64-unknown-linux-gnu=109b074225bf5b9ea3820890876bfdf4ed161adbfaf94b2b4b5984c85ee5d958
	)
	;;
aarch64)
	rust_tree_sum=2c2919ea635ff54cddfaf237b19bd49651463ec3167160131ee04355b496ab4c
	rust_host_sums=(
		cargo-1.99.1-aarch64-unknown-linux-gnu=5156832e0c1254e9b49a79edabdc6d4c35f32f8fc1cf3ca700f268ff96087ab0
		rustc-1.99.1-aarch64-unknown-linux-gnu=acdcdfe09ae1f103aa9a2b7f88903a9588bc2e99288af10e6fbf5514e2e49f25
		rust-std-1.99.1-aarch64-unknown-linux-gnu=e25668477083d6a9ddb87b9beb9c00742225f38233ccb4bfba3afa7a07427f52
	)
	;;
*)
	echo "no Rust $rust_version checksums for $rust_arch" >&2
	exit 1
	;;
esac
rust_sums=("${rust_host_sums[@]}"
	rust-std-1.99.1-x86_64-unknown-linux-musl=1dd241eaeb19ff3b5180461c77bdee93d6cafc669eda9de834e7c06b0ec3ca95
	rust-std-1.99.1-aarch64-unknown-linux-musl=2f3eb0d0610e2b7f6b2121d106e2490ac648decfa0c09b30873bdfc60de6c1ab)

rust_root=${RUNNER_TOOL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/zig-runner-rust}
rust_tool=$rust_root/rust/$rust_version
RUST_HOME=$rust_tool/$rust_arch
rust_digest() { (cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1); }
rust_plain() { [[ -z $(find "$1" ! -type f ! -type d -print -quit 2>/dev/null) ]]; } # a link or a pipe would be in no digest
rust_how="reused $RUST_HOME, its files matching their digest"
if ! { [[ -x $RUST_HOME/bin/cargo ]] && rust_plain "$RUST_HOME" && [[ $(rust_digest "$RUST_HOME") == "$rust_tree_sum" ]]; }; then
	mkdir -p "$rust_tool"
	rust_work=$(mktemp -d "$rust_tool/.part.XXXXXX")
	rust_how="unpacked into $RUST_HOME from checked tarballs"
	trap 'rm -rf "$rust_work"' EXIT
	for rust_entry in "${rust_sums[@]}"; do
		rust_file=${rust_entry%%=*} rust_sum=${rust_entry#*=}
		for rust_attempt in 1 2 3; do
			curl -fsSL --retry 3 -o "$rust_work/$rust_file.tar.xz" "https://static.rust-lang.org/dist/$rust_file.tar.xz" && break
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
		echo "Rust $rust_version for $rust_arch unpacked to files that hash to $rust_got, not $rust_tree_sum: update tree_sum" >&2
		exit 1
	fi
	rust_whole() { rust_plain "$RUST_HOME" && [[ $(rust_digest "$RUST_HOME") == "$rust_tree_sum" ]]; }
	if ! mv -T "$rust_work/home/rust" "$RUST_HOME" 2>/dev/null; then
		if rust_whole; then
			rust_how="another job installed $RUST_HOME at the same time; its files match their digest, so it is used"
		else
			rust_stale=$(mktemp -d "$rust_tool/.stale.XXXXXX")
			mv -T "$RUST_HOME" "$rust_stale/tree" 2>/dev/null || true # moved, never removed in place: another job may be using it
			if mv -T "$rust_work/home/rust" "$RUST_HOME" 2>/dev/null; then
				rust_how="put a tree from checked tarballs at $RUST_HOME"
			elif rust_whole; then
				rust_how="another job put a tree at $RUST_HOME at the same time; its files match their digest, so it is used"
			else
				echo "install-rust.sh: could not put a whole Rust tree at $RUST_HOME" >&2
				exit 1
			fi
			if [[ ! -d $rust_stale/tree ]]; then
				rm -rf "$rust_stale"
				rust_how="$rust_how (the bad tree was already gone)"
			elif rust_plain "$rust_stale/tree" && [[ $(rust_digest "$rust_stale/tree") == "$rust_tree_sum" ]]; then
				rust_how="$rust_how; the tree moved aside was another job's whole one, kept in $rust_stale (removed by a run a day later)"
			else
				rm -rf "$rust_stale"
				rust_how="$rust_how, replacing a tree whose files did not match their digest"
			fi
		fi
	fi
fi
find "$rust_tool" -mindepth 1 -maxdepth 1 \( -name '.stale.*' -o -name '.part.*' \) -mmin +1440 -exec rm -rf {} + 2>/dev/null || true
echo "install-rust.sh: Rust $rust_version for $rust_arch: $rust_how" >&2
export RUST_HOME
export PATH=$RUST_HOME/bin:$PATH
if ! (return 0 2>/dev/null); then echo "$RUST_HOME"; fi
