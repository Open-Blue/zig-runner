#!/usr/bin/env bash
# What a new user does on a new machine: build, test, check and run a job. Use a machine that is safe to lose.
#
#   sudo .github/scripts/test/fresh-install.sh
#   FRESH_INSTALL_SKIP_TESTS=1       not the native tests
#   FRESH_INSTALL_LIFT_APPARMOR=1    allow sandboxes for the run; never in a container
#   FRESH_INSTALL_REGISTER=1         also register with GitHub (GH_SCOPE and GH_TOKEN); never on a public repository
#   FRESH_INSTALL_WORK, FRESH_INSTALL_STORE    its directories; the store's must be root's
set -euo pipefail

root=$(cd "$(dirname "$0")/../../.." && pwd)
work=${FRESH_INSTALL_WORK:-/var/tmp/zig-runner-fresh}
store=${FRESH_INSTALL_STORE:-/var/lib/zig-runner-fresh/store}
log=$work/log
passed=()

if [[ $(id -u) != 0 ]]; then
	echo "fresh-install.sh runs as root (the native tests need it): sudo $0" >&2
	exit 1
fi
mkdir -p "$work" "$log"

owner_uid='' owner_gid='' owner_home=''
if [[ ${SUDO_UID:-0} =~ ^[0-9]+$ && ${SUDO_UID:-0} != 0 && $(stat -c %u "$root") == "$SUDO_UID" ]] &&
	getent passwd "$SUDO_UID" >/dev/null; then
	owner_uid=$SUDO_UID
	owner_gid=${SUDO_GID:-$(id -g "$SUDO_UID")}
	owner_home=$(getent passwd "$owner_uid" | cut -d: -f6)
	HOME=$(getent passwd 0 | cut -d: -f6)
	export HOME
fi

as_owner() { # CMD...: as the user who ran sudo
	if [[ -z $owner_uid ]]; then
		"$@"
		return
	fi
	HOME=$owner_home USER=$(id -un "$owner_uid") LOGNAME=$(id -un "$owner_uid") \
		setpriv --reuid="$owner_uid" --regid="$owner_gid" --init-groups -- "$@"
}

lifted_apparmor=0
restrict=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
finish() { # puts the AppArmor setting and the checkout's owner back
	if ((lifted_apparmor)); then
		echo 1 >"$restrict" || true
	fi
	if [[ -n $owner_uid ]]; then
		find "$root" -xdev ! -uid "$owner_uid" -exec chown -h "$owner_uid:$owner_gid" {} + || true
	fi
}
trap finish EXIT

stage() { # NAME CMD...: runs CMD with its output in $log/NAME.log, echoing the tail on failure
	local name=$1 start=$SECONDS
	shift
	echo "== $name"
	local rc=0
	set +e
	(
		set -e # of its own: inside `if ! cmd`, bash turns it off
		"$@"
	) >"$log/$name.log" 2>&1
	rc=$?
	set -e
	if ((rc != 0)); then
		tail -n 40 "$log/$name.log" >&2
		echo "== $name FAILED after $((SECONDS - start)) s (full output: $log/$name.log)" >&2
		exit 1
	fi
	passed+=("$name $((SECONDS - start)) s")
	echo "== $name ok, $((SECONDS - start)) s"
}

do_packages() {
	if command -v apt-get >/dev/null; then
		"$root/.github/scripts/setup/apt.sh" install git curl xz-utils ca-certificates util-linux iproute2 nftables procps sudo \
			openssl python3
	elif command -v dnf >/dev/null; then
		dnf install -y git curl xz sudo ca-certificates util-linux iproute nftables procps-ng openssl python3
	else
		echo "no apt-get or dnf: install git, curl, xz, util-linux, iproute2, nftables, procps" >&2
		exit 1
	fi
}

do_zig() {
	touch "$work/github-path"
	GITHUB_PATH=$work/github-path RUNNER_TOOL_CACHE=$work/tools "$root/.github/scripts/setup/install-zig.sh"
}

do_build() {
	(cd "$root/runner" && as_owner zig build -Doptimize=ReleaseSafe)
	test -x "$root/runner/zig-out/bin/runner"
}

do_tests() {
	cd "$root/runner"
	local rc=0 part
	for part in 1/2 2/2; do
		ZIG_RUNNER_REQUIRE_NATIVE=1 ZIG_TEST_NATIVE_AS_ROOT=1 ZIG_TEST_PART=$part ../.github/scripts/test/zig-test.sh || rc=1
	done
	return $rc
}

do_check() { # `--check` with no credentials leaves the machine as it was
	local fwd_before existed=0 dir free_mb cap_mb rc=0
	fwd_before=$(cat /proc/sys/net/ipv4/ip_forward)
	[[ -e $store ]] && existed=1
	dir=$store
	while [[ ! -e $dir ]]; do dir=$(dirname "$dir"); done
	free_mb=$(df -Pm "$dir" | awk 'NR == 2 { print $4 }')
	cap_mb=$((free_mb / 8))
	env -u GH_TOKEN -u GH_APP_ID -u GH_APP_PRIVATE_KEY_FILE -u GH_APP_PRIVATE_KEY \
		RUNNER_NATIVE_STORE="$store" RUNNER_NATIVE_STORE_MAX_MB="$cap_mb" \
		RUNNER_NATIVE_VOLUMES_MAX_MB="$cap_mb" RUNNER_NATIVE_IMAGES_MAX_MB="$cap_mb" \
		"$root/runner/zig-out/bin/runner" --check >"$work/check.out" 2>&1 || rc=$?
	cat "$work/check.out"
	if grep -q -- '--accept-unsafe=[a-z-]* accepts it' "$work/check.out"; then
		echo "--check found something unsafe on this machine, which fresh-install.sh does not accept:" >&2
		grep -- '--accept-unsafe=[a-z-]* accepts it' "$work/check.out" >&2
	fi
	if ((rc != 0)); then
		echo "--check exited $rc" >&2
		return 1
	fi
	grep -qx 'check: ready' "$work/check.out"
	if [[ $(cat /proc/sys/net/ipv4/ip_forward) != "$fwd_before" ]]; then
		echo "--check changed net.ipv4.ip_forward" >&2
		return 1
	fi
	if ((existed == 0)) && [[ -e $store ]]; then
		echo "--check made the store $store" >&2
		return 1
	fi
}

write_job() { # two script steps, as GitHub would send them
	cat >"$work/job.json" <<'JSON'
{"plan":{"planId":"fresh-install"},"jobId":"fresh-install",
 "contextData":{"github":{"t":2,"d":[{"k":"repository","v":"fresh/install"},{"k":"sha","v":"0123456789012345678901234567890123456789"},{"k":"ref","v":"refs/heads/main"},{"k":"ref_name","v":"main"},{"k":"event_name","v":"push"},{"k":"workflow_ref","v":"fresh/install/.github/workflows/fresh.yml@refs/heads/main"}]}},
 "resources":{"endpoints":[{"name":"SystemVssConnection","url":"https://pipelines.invalid/","authorization":{"parameters":{"AccessToken":"none"},"scheme":"OAuth"},"data":{}}]},
 "steps":[
  {"type":"action","reference":{"type":"script"},"id":"s1","name":"Where it runs","contextName":"s1","condition":"success()",
   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"set -e; grep PRETTY_NAME /etc/os-release; id -u; echo \"cwd=$PWD\"; echo hello > greeting"}}]}},
  {"type":"action","reference":{"type":"script"},"id":"s2","name":"A later step sees the first","contextName":"s2","condition":"success()",
   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"test \"$(cat greeting)\" = hello && echo fresh-install-job-ok"}}]}}
 ]}
JSON
}

do_job() {
	write_job
	mkdir -p "$store"
	env RUNNER_NATIVE_STORE="$store" \
		RUNNER_TRUSTED_REFS=refs/heads/main RUNNER_TRUSTED_EVENTS=push \
		"$root/runner/zig-out/bin/runner" --exec-job "$work/job.json" 2>&1 | tee "$work/job.out"
	grep -q '^job succeeded' "$work/job.out"
	grep -q 'Engine: native' "$work/job.out"
	grep -q 'fresh-install-job-ok' "$work/job.out"
}

do_register() {
	: "${GH_SCOPE:?FRESH_INSTALL_REGISTER=1 needs GH_SCOPE (owner/repo, or org:NAME)}"
	if [[ -z ${GH_TOKEN:-} && -z ${GH_APP_ID:-} ]]; then
		echo "FRESH_INSTALL_REGISTER=1 needs GH_TOKEN, or GH_APP_ID with GH_APP_PRIVATE_KEY_FILE" >&2
		exit 1
	fi
	local label seconds=${FRESH_INSTALL_REGISTER_SECONDS:-90}
	label=fresh-install-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
	echo "registering with label $label for $seconds s; dispatch a job with runs-on: [self-hosted, $label]"
	env RUNNER_NATIVE_STORE="$store" RUNNER_COUNT=1 \
		RUNNER_LABELS="self-hosted,linux,$label" RUNNER_NAME_PREFIX=fresh \
		RUNNER_TRUSTED_REFS=refs/heads/main RUNNER_TRUSTED_EVENTS=push,workflow_dispatch \
		timeout -s TERM "$seconds" "$root/runner/zig-out/bin/runner" 2>&1 | tee "$work/register.out" || true
	grep -q "listening for jobs" "$work/register.out"
}

cd "$root"
# shellcheck source=/dev/null
os=$(. /etc/os-release && echo "$PRETTY_NAME")
echo "fresh install of $(git rev-parse --short HEAD) on $os, $(uname -m), kernel $(uname -r)"

stage packages do_packages
stage zig do_zig
PATH=$(tail -n 1 "$work/github-path"):$PATH
export PATH
stage build do_build

if [[ -r $restrict && $(cat "$restrict") == 1 ]]; then
	if [[ ${FRESH_INSTALL_LIFT_APPARMOR:-} == 1 ]]; then
		lifted_apparmor=1
		echo 0 >"$restrict"
	else
		echo "note: AppArmor restricts unprivileged user namespaces here; rootless native tests may fail" \
			"(FRESH_INSTALL_LIFT_APPARMOR=1, or the README's profile)"
	fi
fi

if ! nft list chain ip filter FORWARD >/dev/null 2>&1; then
	nft add table ip filter
	nft add chain ip filter FORWARD '{ type filter hook forward priority 0; policy drop; }'
	echo "note: added an nftables FORWARD chain with policy drop (ip filter), as the runner asks"
fi

stage check do_check
if [[ ${FRESH_INSTALL_SKIP_TESTS:-} != 1 ]]; then
	stage native-tests-as-root do_tests
	grep -E 'tests? passed|passed;|skipped|failed' "$log/native-tests-as-root.log" | tail -n 5 || true
fi
stage job do_job
if [[ ${FRESH_INSTALL_REGISTER:-} == 1 ]]; then
	stage register do_register
fi

echo
echo "fresh install: all stages passed"
printf '  %s\n' "${passed[@]}"
