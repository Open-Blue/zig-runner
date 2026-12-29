#!/usr/bin/env bash
# Installs Ubuntu packages, from a mirror when the archive does not answer.
#
#   apt.sh install [apt-get options] PACKAGE[=VERSION]...    as root
#   apt.sh mirror-prefix ARCH CODENAME    for a container build: the command that picks a mirror
#   apt.sh mirror-suffix                  and the one that puts the sources back
#   apt.sh probe ARCH CODENAME            one line on how the archive answers now
set -euo pipefail

apt_dir=${APT_DIR:-/etc/apt}
backup=/var/tmp/zig-runner-apt-orig

amd64_mirrors="http://mirrors.edge.kernel.org/ubuntu/ http://mirror.us.leaseweb.net/ubuntu/"
arm64_mirrors="http://mirrors.ocf.berkeley.edu/ubuntu-ports/ http://ftp.tu-chemnitz.de/pub/linux/ubuntu-ports/"

official='https?://[A-Za-z0-9.]*(archive|security|ports)[.]ubuntu[.]com/ubuntu(-ports)?/?'

mirrors_for() {
	if [[ -n ${APT_MIRRORS:-} ]]; then
		echo "$APT_MIRRORS"
		return
	fi
	case $1 in
	amd64) echo "$amd64_mirrors" ;;
	arm64) echo "$arm64_mirrors" ;;
	esac
}

primary_probe() { # ARCH CODENAME: the archive's own index
	if [[ -n ${APT_PRIMARY_PROBE:-} ]]; then
		echo "$APT_PRIMARY_PROBE"
	elif [[ $1 == amd64 ]]; then
		echo "http://archive.ubuntu.com/ubuntu/dists/$2/InRelease"
	else
		echo "http://ports.ubuntu.com/ubuntu-ports/dists/$2/InRelease"
	fi
}

answers() { # URL: within seconds; what it said is in `probe_said`
	if ! command -v curl >/dev/null; then
		probe_said="$1: not probed (no curl), taken to answer"
		return 0
	fi
	local said errors rc=0
	errors=$(mktemp)
	said=$(curl -fsS -o /dev/null -w '%{http_code} in %{time_total} s' --max-time 10 --retry 2 --retry-delay 1 "$1" 2>"$errors") || rc=$?
	if ((rc == 0)); then
		probe_said="$1 answered: $said"
	else
		probe_said="$1 failed (curl exit $rc, last try $said: $(tail -n 1 "$errors")); up to 3 tries of at most 10 s each"
	fi
	rm -f "$errors"
	return "$rc"
}

rewrite_command() { # MIRROR DIR: the sed command that points the sources in DIR at it
	printf '%s' "mkdir -p $backup && cp -a --parents $2/sources.list $2/sources.list.d $2/apt-mirrors.txt $backup 2>/dev/null; " \
		"for f in $2/sources.list $2/sources.list.d/*.sources $2/sources.list.d/*.list $2/apt-mirrors.txt; do " \
		"[ -f \"\$f\" ] && sed -i -E 's#$official#$1#g' \"\$f\"; done; true"
}

mirror_suffix() {
	printf ' && %s' "cp -a $backup/${1:?apt dir}/. $1/ && rm -rf $backup"
}

mirror_prefix() { # ARCH CODENAME: prints the command; what it probed goes to stderr
	local arch=${1:?arch} codename=${2:?codename} mirror
	if answers "$(primary_probe "$arch" "$codename")"; then
		echo "apt.sh: $probe_said; the container keeps its own sources" >&2
		return 0
	fi
	echo "apt.sh: $probe_said" >&2
	for mirror in $(mirrors_for "$arch"); do
		if answers "${mirror}dists/$codename/InRelease"; then
			echo "apt.sh: $probe_said; the container's sources are pointed at $mirror" >&2
			printf '%s && ' "$(rewrite_command "$mirror" /etc/apt)"
			return 0
		fi
		echo "apt.sh: $probe_said" >&2
	done
	echo "apt.sh: no fallback mirror answered either; the container keeps its own sources" >&2
}

probe_primary() { # ARCH CODENAME: never fails
	answers "$(primary_probe "${1:?arch}" "${2:?codename}")" || true
	echo "$probe_said"
}

apt_install() {
	local flags=() arch codename mirror saved sources
	while [[ ${1:-} == -* ]]; do
		flags+=("$1")
		shift
	done
	(($# > 0)) || {
		echo "apt.sh install: no packages" >&2
		exit 2
	}
	arch=$(dpkg --print-architecture)

	attempt() { # each step has a time limit
		local opts=(-o Acquire::Retries=2 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20)
		timeout 300 apt-get update -q --error-on=any "${opts[@]}" &&
			DEBIAN_FRONTEND=noninteractive timeout 600 apt-get install -y -q "${flags[@]}" "${opts[@]}" "$@"
	}

	codename=$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release)

	if [[ $(sed -n 's/^ID=//p' /etc/os-release | tr -d '"') != ubuntu ]]; then
		echo "apt.sh: not Ubuntu; installing from the configured sources, with no fallback mirror" >&2
		attempt "$@"
		return
	fi

	if answers "$(primary_probe "$arch" "$codename")"; then
		echo "apt.sh: $probe_said; installing from the configured sources" >&2
		attempt "$@" && return 0
		echo "apt.sh: apt-get failed against the configured sources" >&2
	else
		echo "apt.sh: $probe_said" >&2
	fi

	saved=$(mktemp -d)
	sources=("$apt_dir/sources.list" "$apt_dir"/sources.list.d/*.sources "$apt_dir"/sources.list.d/*.list "$apt_dir/apt-mirrors.txt")
	local f
	for f in "${sources[@]}"; do
		[[ -f $f ]] && cp -p "$f" "$saved/$(echo "$f" | tr / _)"
	done
	for mirror in $(mirrors_for "$arch"); do
		if ! answers "${mirror}dists/$codename/InRelease"; then
			echo "apt.sh: $probe_said" >&2
			continue
		fi
		echo "apt.sh: $probe_said" >&2
		echo "::warning::apt failed against the configured sources: trying $mirror"
		for f in "${sources[@]}"; do
			[[ -f $f ]] && sed -E "s#$official#$mirror#g" "$saved/$(echo "$f" | tr / _)" >"$f"
		done
		if attempt "$@"; then
			rm -rf "$saved"
			return 0
		fi
	done
	for f in "${sources[@]}"; do
		[[ -f $f ]] && cp -p "$saved/$(echo "$f" | tr / _)" "$f"
	done
	rm -rf "$saved"
	echo "apt.sh: no archive or mirror worked" >&2
	return 1
}

case ${1:-} in
install)
	shift
	apt_install "$@"
	;;
mirror-prefix)
	shift
	mirror_prefix "$@"
	;;
mirror-suffix)
	mirror_suffix /etc/apt
	;;
probe)
	shift
	probe_primary "$@"
	;;
mirror-list)
	APT_MIRRORS='' mirrors_for "${2:?ARCH}" | tr ' ' '\n'
	;;
*)
	echo "usage: apt.sh install [apt-get options] PACKAGE... | apt.sh mirror-prefix ARCH CODENAME | apt.sh probe ARCH CODENAME | apt.sh mirror-list ARCH" >&2
	exit 2
	;;
esac
