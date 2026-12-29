#!/usr/bin/env bash
# Runs a command as root in a VM with the oldest kernel the runner supports.
#
#   oldest-kernel.sh ENV COMMAND...    ENV: the variables to keep, by commas
set -euo pipefail

kernel=5.19.0-50-generic
archive=http://archive.ubuntu.com/ubuntu/pool/main/l
root_url=https://cloud-images.ubuntu.com/releases/resolute/release-20261212/ubuntu-26.04-server-cloudimg-amd64-root.tar.xz
root_sha=38f3416bfa1a1d806598cf1185752eaaa8d862a0838cc2ef4eb59fb77272ed63

env_names=${1:?usage: oldest-kernel.sh ENV COMMAND...}
shift
[[ -e /dev/kvm ]] || {
	echo "oldest-kernel: no /dev/kvm here" >&2
	exit 1
}

work=$(mktemp -d -p "${RUNNER_TEMP:-/var/tmp}")
free=$(df --output=avail -BG "$work" | tail -n 1 | tr -dc 0-9)
((free >= 12)) || {
	echo "oldest-kernel: $work has $free GB free, and the VM's disk needs 12: a full one fails tests that are not at fault" >&2
	rmdir "$work"
	exit 1
}
mnt=$work/mnt
# shellcheck disable=SC2329 # run by the trap
cleanup() {
	if mountpoint -q "$mnt"; then sudo umount "$mnt"; fi
	rm -rf "$work"
}
trap cleanup EXIT
cache=${OLDEST_KERNEL_CACHE:-$work}
mkdir -p "$cache" "$mnt" "$work/kernel"

fetch() { # FILE URL SHA256: into the cache, checked every time
	[[ -f $cache/$1 ]] || curl -fsSL --retry 5 -o "$cache/$1" "$2"
	echo "$3  $cache/$1" | sha256sum -c --quiet -
}
fetch image.deb "$archive/linux-signed-hwe-5.19/linux-image-${kernel}_5.19.0-50.50_amd64.deb" \
	3870903c517de262300e6afeafc0ad41aba348be7f96ee258d13856e9dbe3665 &
image=$!
fetch modules.deb "$archive/linux-hwe-5.19/linux-modules-${kernel}_5.19.0-50.50_amd64.deb" \
	641f00e06fc36fd5443ed6b29f01a4de4b84810db424088750464eaf53ab6c89 &
modules=$!
fetch root.tar.xz "$root_url" "$root_sha"
wait "$image"
wait "$modules"
dpkg-deb -x "$cache/image.deb" "$work/kernel"
dpkg-deb -x "$cache/modules.deb" "$work/kernel"

truncate -s 24G "$work/disk"
mkfs.ext4 -q -F "$work/disk"
sudo mount -o loop "$work/disk" "$mnt"
sudo tar -xJf "$cache/root.tar.xz" -C "$mnt" --numeric-owner --xattrs --xattrs-include='*'
sudo cp -r "$work/kernel/lib/modules/$kernel" "$mnt/usr/lib/modules/"
sudo depmod -b "$mnt/usr" "$kernel" 2>/dev/null || sudo depmod -b "$mnt" "$kernel"
: | sudo tee "$mnt/etc/fstab" >/dev/null
sudo touch "$mnt/etc/cloud/cloud-init.disabled"
printf '[Match]\nName=en*\n[Network]\nDHCP=yes\n' | sudo tee "$mnt/etc/systemd/network/10-dhcp.network" >/dev/null

top=$(cd "$(dirname "$0")/../../.." && pwd)
paths=()
while IFS= read -r p; do [[ -z $p ]] || paths+=("$(realpath "$p")"); done <<<"${OLDEST_KERNEL_PATHS:-}"
command=()
for arg in "$@"; do
	if [[ -f $arg ]]; then
		arg=$(realpath "$arg")
		paths+=("$arg")
	fi
	command+=("$arg")
done
copy() { sudo tar -cPf - --transform='flags=rh;s,^/,,' "$@" | sudo tar -xf - -C "$mnt"; }
copy --exclude="$top/.git" --exclude="$top/runner/.zig-cache" --exclude="$top/runner/zig-out" "$top"
((${#paths[@]} == 0)) || copy "${paths[@]}" # some are in the compiler's cache, left out above

{
	echo '#!/usr/bin/env bash'
	echo 'export HOME=/root'
	IFS=, read -ra names <<<"$env_names"
	for name in "${names[@]}"; do [[ -z ${!name+set} ]] || printf 'export %s=%q\n' "$name" "${!name}"; done
	# shellcheck disable=SC2016 # the VM's shell expands it
	echo 'echo "oldest-kernel: running on Linux $(uname -r)"'
	echo 'nft add table ip filter && nft add chain ip filter FORWARD "{ type filter hook forward priority 0; policy drop; }"'
	printf 'cd %q && mkdir -p .zig-cache/tmp &&' "$PWD"
	printf ' %q' "${command[@]}"
	# shellcheck disable=SC2016 # the VM's shell expands it
	printf '\necho "$? $(uname -r)" >/oldest-kernel.status\nsync\n'
} | sudo tee "$mnt/oldest-kernel.run" >/dev/null
sudo chmod 0755 "$mnt/oldest-kernel.run"
sudo tee "$mnt/etc/systemd/system/oldest-kernel.service" >/dev/null <<'UNIT'
[Unit]
Wants=network-online.target
After=network-online.target multi-user.target
SuccessAction=poweroff-force
FailureAction=poweroff-force
[Service]
Type=oneshot
ExecStart=/bin/bash -c 'exec /oldest-kernel.run >/dev/ttyS0 2>&1'
Delegate=yes
TimeoutStartSec=infinity
UNIT
sudo mkdir -p "$mnt/etc/systemd/system/multi-user.target.wants"
sudo ln -s ../oldest-kernel.service "$mnt/etc/systemd/system/multi-user.target.wants/"
sudo ln -sf /dev/null "$mnt/etc/systemd/system/serial-getty@ttyS0.service"
sudo ln -sf /dev/null "$mnt/etc/systemd/system/tmp.mount"
sudo umount "$mnt"

mb=${OLDEST_KERNEL_MB:-$(($(awk '/^MemTotal/ {print $2}' /proc/meminfo) / 2048))}
sudo qemu-system-x86_64 -machine pc,accel=kvm -cpu host -smp "$(nproc)" -m "$mb" \
	-display none -monitor none -serial stdio -no-reboot \
	-drive "file=$work/disk,format=raw,if=ide,cache=unsafe" -nic user,model=virtio-net-pci,ipv6=off \
	-kernel "$work/kernel/boot/vmlinuz-$kernel" \
	-append "root=/dev/sda rw console=ttyS0 quiet loglevel=1 systemd.show_status=0 panic=-1 TERM=dumb" </dev/null | tr -d '\r'

sudo mount -o loop,ro "$work/disk" "$mnt"
status=
ran=
[[ ! -f $mnt/oldest-kernel.status ]] || read -r status ran <"$mnt/oldest-kernel.status"
[[ $ran == "$kernel" ]] || {
	echo "oldest-kernel: the VM stopped before the command ended (kernel: ${ran:-unknown})" >&2
	exit 1
}
echo "oldest-kernel: status $status on Linux $ran"
exit "$status"
