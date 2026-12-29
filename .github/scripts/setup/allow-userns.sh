#!/usr/bin/env bash
# Lets this machine's users make sandboxes, which Ubuntu's AppArmor forbids by default.
set -euo pipefail

proc=${ALLOW_USERNS_PROC_SYS:-/proc/sys}
if [[ -n ${ALLOW_USERNS_SUDO+set} ]]; then
	read -r -a as_root <<<"$ALLOW_USERNS_SUDO"
elif ((EUID == 0)); then
	as_root=()
else
	as_root=(sudo)
fi
key=$proc/kernel/apparmor_restrict_unprivileged_userns

value() { # FILE: its content, or "absent" when the kernel has no such file
	if [[ -r $1 ]]; then cat "$1"; else echo absent; fi
}

echo "allow-userns: kernel $(uname -r)"
if [[ ! -e $key ]]; then
	echo "allow-userns: kernel.apparmor_restrict_unprivileged_userns does not exist on this kernel;" \
		"AppArmor restricts nothing here, so there is nothing to lift"
	echo "allow-userns: kernel.unprivileged_userns_clone=$(value "$proc/kernel/unprivileged_userns_clone")" \
		"user.max_user_namespaces=$(value "$proc/user/max_user_namespaces")"
	exit 0
fi

before=$(cat "$key")
echo "allow-userns: kernel.apparmor_restrict_unprivileged_userns exists, before: $before"
if ! echo 0 | "${as_root[@]}" tee "$key" >/dev/null; then
	echo "allow-userns: could not write 0 to $key" >&2
	exit 1
fi
after=$(cat "$key")
echo "allow-userns: kernel.apparmor_restrict_unprivileged_userns after: $after"
if [[ $after != 0 ]]; then
	echo "allow-userns: wrote 0 but the kernel still says $after; rootless native tests will fail" >&2
	exit 1
fi
