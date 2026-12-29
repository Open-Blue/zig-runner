#!/usr/bin/env bash
# Compiles and runs the runner's tests, without `zig build` (docs/CI.md, "test").
#
#   ZIG_TEST_FILTER=NAMES           only tests whose names contain one of these lines
#   ZIG_TEST_NATIVE_AS_ROOT=1       the native backend's tests, as root
#   ZIG_TEST_IN_CONTAINER=1         in Docker, on overlayfs
#   ZIG_TEST_OLDEST_KERNEL=1        with AS_ROOT: in a VM (oldest-kernel.sh)
#   ZIG_TEST_SANITIZE_THREAD=1      under ThreadSanitizer
#   ZIG_TEST_KILL_CHECK=1           a killed test's leftovers (leak-kill-test.sh)
#   ZIG_RUNNER_REQUIRE_NATIVE=1     fail, not skip, where a sandbox cannot be made
set -euo pipefail
cd "$(dirname "$0")/../../../runner"

# shellcheck source=.github/scripts/build/zig-modules.sh
. ../.github/scripts/build/zig-modules.sh

mkdir -p .zig-cache
scratch=$(mktemp -d "$PWD/.zig-cache/zig-test.XXXXXX") # not /tmp, which can be memory
stop="tests-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
echo "::stop-commands::$stop" >&2
trap 'echo "::$stop::" >&2; rm -rf "$scratch"' EXIT
git describe --tags --always --dirty --abbrev=8 >"$scratch/version"

zig_modules "$scratch" "$scratch/version"
plain=("${modules[@]}")
tests=("${plain[@]}")
runner=("${plain[@]}")
if [[ ${ZIG_TEST_SANITIZE_THREAD:-} == 1 ]]; then
	tsan_supp=$(realpath ../.github/tsan.supp)
	export TSAN_OPTIONS="suppressions=$tsan_supp ${TSAN_OPTIONS:-}"
	symbolizer=$(command -v llvm-symbolizer || true)
	if [[ -z $symbolizer ]]; then
		newest=$(compgen -c llvm-symbolizer- | sort -V | tail -n 1 || true)
		[[ -z $newest ]] || symbolizer=$(command -v "$newest" || true)
	fi
	if [[ -n $symbolizer ]]; then
		TSAN_OPTIONS="external_symbolizer_path=$symbolizer $TSAN_OPTIONS"
		echo "zig-test.sh: ThreadSanitizer reports symbolized by $symbolizer" >&2
	else
		echo "zig-test.sh: no llvm-symbolizer found; ThreadSanitizer reports fall back to addr2line (slow)" >&2
	fi
	../.github/scripts/test/tsan-mremap-check.sh >&2
	zig_modules "$scratch" "$scratch/version" -fsanitize-thread
	tests=("${modules[@]}")
	runner=("${modules[@]}")
fi

export ZIG_RUNNER_TEST_EXE="$scratch/runner"
ZIG_RUNNER_TEST_ZIG=$(dirname "$(realpath "$(command -v zig)")")
export ZIG_RUNNER_TEST_ZIG
zig build-exe tools/test_shards.zig -femit-bin="$scratch/test_shards" &
shards_exe=$!
zig build-exe "${runner[@]}" --name runner -femit-bin="$scratch/runner" &
runner_exe=$!
run=()
filter=()
if [[ ${ZIG_TEST_NATIVE_AS_ROOT:-} == 1 ]]; then
	filter=(--test-filter native)
	root_env=ZIG_RUNNER_TEST_EXE,ZIG_RUNNER_TEST_ZIG,ZIG_RUNNER_REQUIRE_NATIVE,ZIG_RUNNER_SERVICE_IMAGES,ZIG_RUNNER_DOCKERFILE_ORACLE,ZIG_RUNNER_DOCKERFILE_ORACLE_ONLY,ZIG_TEST_STORE_STRESS_SECONDS,ZIG_TEST_STORE_STRESS_PROCS,ZIG_TEST_STORE_STRESS_SEED,ZIG_TEST_CANCEL_SWEEP,ZIG_TEST_CANCEL_SWEEP_SEED,ZIG_TEST_SHARDS,ZIG_TEST_SHARD_MB,ZIG_TEST_PART,ZIG_TEST_TIMES,ZIG_TEST_HEAVY_CHECK,ZIG_TEST_FULL,ZIG_TEST_SANITIZE_THREAD,TSAN_OPTIONS
	if [[ ${ZIG_TEST_OLDEST_KERNEL:-} == 1 ]]; then
		OLDEST_KERNEL_PATHS=$(printf '%s\n' "$scratch" "$ZIG_RUNNER_TEST_ZIG" "${ZIG_RUNNER_SERVICE_IMAGES:-}")
		export OLDEST_KERNEL_PATHS
		run+=("$PWD/../.github/scripts/test/oldest-kernel.sh" "$root_env")
	else
		run+=(sudo "--preserve-env=$root_env")
	fi
fi
if [[ -n ${ZIG_TEST_FILTER:-} ]]; then
	filter=()
	while IFS= read -r name; do
		[[ -z $name ]] || filter+=(--test-filter "$name")
	done <<<"$ZIG_TEST_FILTER"
fi
if [[ ${ZIG_TEST_IN_CONTAINER:-} == 1 ]]; then
	image=$(tr -d '\n' <../runner/src/steps/ubuntu.zig | grep -oE '"ubuntu:24\.04" *\+\+ *"@sha256:[a-f0-9]{64}"' | tr -d '" +')
	[[ -n $image ]] || {
		echo "zig-test.sh: no ubuntu:24.04 in runner/src/steps/ubuntu.zig" >&2
		exit 1
	}
	for attempt in 1 2 3; do
		docker pull -q "$image" >/dev/null && break
		((attempt < 3)) || exit 1
		sleep $((attempt * 10))
	done
	cat >"$scratch/in-container" <<'SCRIPT'
#!/usr/bin/env bash
set -uo pipefail
image=$1 scratch=$2 shards=$3 bin=$4
# ZIG_TEST_CONTAINER_ARGS: more arguments for `docker run`, such as memory limits.
read -ra extra <<<"${ZIG_TEST_CONTAINER_ARGS:-}"
# --init: a step's timeout sends SIGTERM, which a container's PID 1 would otherwise ignore.
docker run --rm --init --user "$(id -u):$(id -g)" -w /tmp "${extra[@]}" \
	-v "$scratch:$scratch:ro" \
	-e ZIG_RUNNER_TEST_EXE -e ZIG_TEST_SHARDS -e ZIG_TEST_SHARD_MB -e ZIG_TEST_FULL -e ZIG_TEST_TIMES "$image" "$shards" "$bin" 2>&1 | tee "$scratch/container.log"
status=${PIPESTATUS[0]}
# ZIG_TEST_MIN_PASSED: a floor on the tests that passed, so a mistake that skips nearly all of
# them (the container's directory, the runner binary) cannot stay green.
passed=$(sed -n 's/^\([0-9][0-9]*\) passed;.*/\1/p' "$scratch/container.log" | tail -n 1)
if ((status == 0)) && ((${passed:-0} < ${ZIG_TEST_MIN_PASSED:-1})); then
	echo "zig-test.sh: ${passed:-0} tests passed in the container, fewer than the ${ZIG_TEST_MIN_PASSED:-1} expected" >&2
	exit 1
fi
exit "$status"
SCRIPT
	chmod +x "$scratch/in-container"
	run+=("$scratch/in-container" "$image" "$scratch")
fi
if [[ ${ZIG_TEST_KILL_CHECK:-} == 1 ]]; then
	filter=(--test-filter "a chain of directories deeper than a pass gets through")
	run+=("$PWD/../.github/scripts/test/leak-kill-test.sh" "$scratch/test_shards")
else
	run+=("$scratch/test_shards")
fi
zig test "${tests[@]}" "${filter[@]}" --test-no-exec -femit-bin="$scratch/tests"
wait "$shards_exe"
wait "$runner_exe"
"${run[@]}" "$scratch/tests" # not by `zig test`, which would hold 2.4 GB of its compile until they end
