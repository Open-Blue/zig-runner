# `zig_cc_env TRIPLE` points cargo's C compiler, linker and archiver at the pinned Zig (docs/rust-net.md).
zig_glibc=2.28
zig_cc_env() {
	local triple=$1 here host host_upper upper
	here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
	host=$(uname -m)-unknown-linux-gnu
	host_upper=$(tr a-z- A-Z_ <<<"$host")
	upper=$(tr a-z- A-Z_ <<<"$triple")
	ZR_ZIG_HOST_TARGET=$(uname -m)-linux-gnu.$zig_glibc
	if [[ $triple == "$host" ]]; then
		ZR_ZIG_TARGET=$ZR_ZIG_HOST_TARGET
	else
		ZR_ZIG_TARGET=${triple%%-*}-linux-${triple##*-}
	fi
	export ZR_ZIG_TARGET ZR_ZIG_HOST_TARGET
	export "CC_${triple//-/_}=$here/zig-cc.sh"
	export "AR_${triple//-/_}=$here/zig-ar.sh"
	export "CARGO_TARGET_${upper}_LINKER=$here/zig-cc.sh"
	if [[ $triple != "$host" ]]; then
		export "CC_${host//-/_}=$here/zig-cc-host.sh"
		export "AR_${host//-/_}=$here/zig-ar.sh"
		export "CARGO_TARGET_${host_upper}_LINKER=$here/zig-cc-host.sh"
	fi
}
