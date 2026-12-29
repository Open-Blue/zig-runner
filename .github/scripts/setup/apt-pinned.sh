#!/usr/bin/env bash
# Installs Ubuntu packages at exact versions, for tools whose version a result depends on.
set -uo pipefail

apt_sh=${APT_SH:-$(dirname "$0")/apt.sh}
status=0
"$apt_sh" install "$@" || status=$?
((status == 0)) && exit 0

echo "::group::apt-pinned: what the archive offers"
for arg in "$@"; do
	[[ $arg == *=* ]] || continue
	pkg=${arg%%=*}
	echo "apt-pinned: pinned $arg"
	apt-cache policy "$pkg" 2>&1 || true
	apt-cache madison "$pkg" 2>&1 || true
done
echo "::endgroup::"
pins=()
for arg in "$@"; do [[ $arg == *=* ]] && pins+=("$arg"); done
echo "::error title=Pinned apt package failed to install::${pins[*]} (exit $status): the archive's versions are in the log above; check the new one and update the pin"
exit "$status"
